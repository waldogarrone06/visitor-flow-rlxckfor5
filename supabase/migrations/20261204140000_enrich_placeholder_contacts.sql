-- ONE-OFF data fix: enriquecer contatos placeholder "Contato (telefone)" com o
-- nome real do WhatsApp, consultado na Evolution API via pg_net (a extensão já
-- está instalada neste projeto). Nada de nome inventado: só grava se a
-- Evolution devolver um "name" não vazio para o número.
--
-- Credenciais da Evolution (api_url + apikey) ficam SEMPRE no banco
-- (public.user_integrations / public.integration_secrets) — nunca neste
-- arquivo. Tokens de execução (CONTACTS_ENRICH_TOKEN) seguem em secret.
--
-- Idempotente: um contato só é atualizado se o nome atual ainda for
-- placeholder; o UPDATE trava por .like 'Contato (%'.

DO $$
DECLARE
  v_api_url text;
  v_api_key text;
  v_instance text;
  v_req_id bigint;
  v_profile jsonb;
  v_new_name text;
  r record;
  v_updated int := 0;
  v_kept int := 0;
BEGIN
  -- 1) Integração da Evolution (mesma usada pelas functions whatsapp-*)
  SELECT i.whatsapp_api_url, s.whatsapp_api_token, i.whatsapp_instance_id
    INTO v_api_url, v_api_key, v_instance
    FROM public.user_integrations i
    JOIN public.integration_secrets s ON s.user_id = i.user_id
   WHERE i.whatsapp_api_url IS NOT NULL
     AND i.whatsapp_instance_id IS NOT NULL
     AND s.whatsapp_api_token IS NOT NULL
   LIMIT 1;

  IF v_api_url IS NULL OR v_api_key IS NULL OR v_instance IS NULL THEN
    RAISE NOTICE 'Evolution nao configurada - nada a enriquecer';
    RETURN;
  END IF;

  -- Normaliza a base URL (mesmo tratamento das edge functions whatsapp-*)
  v_api_url := regexp_replace(v_api_url, '^(POST|GET|PUT|DELETE)\s+', '', 'i');
  v_api_url := btrim(v_api_url, '/');
  v_api_url := regexp_replace(v_api_url, '/(message/sendText|instance/connect|instance/create)$', '');

  -- 2) Só placeholders podem ser atualizados
  CREATE TEMP TABLE _placeholder_contacts ON COMMIT DROP AS
    SELECT id, phone, name
      FROM public.contacts
     WHERE name LIKE 'Contato (%';

  RAISE NOTICE 'Placeholders encontrados: %', (SELECT count(*) FROM _placeholder_contacts);

  -- 3) Para cada placeholder, pergunta o perfil real na Evolution
  FOR r IN SELECT id, phone, name FROM _placeholder_contacts LOOP
    v_profile := NULL;
    v_new_name := NULL;

    BEGIN
      -- pg_net: chamada HTTP async; aguardamos logo abaixo pelo id
      SELECT net.http_post(
        url    := v_api_url || '/chat/fetchProfile/' || v_instance,
        body   := jsonb_build_object('number', r.phone),
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'apikey', v_api_key,
          'GlobalApiKey', v_api_key,
          'Authorization', 'Bearer ' || v_api_key
        ),
        timeout_milliseconds := 20000
      ) INTO v_req_id;

      -- Espera a resposta assíncrona do pg_net (até ~10s)
      FOR i IN 1..50 LOOP
        PERFORM pg_sleep(0.2);
        SELECT content INTO v_profile
          FROM net._http_response
         WHERE id = v_req_id AND status_code IS NOT NULL
         LIMIT 1;
        EXIT WHEN v_profile IS NOT NULL;
      END LOOP;
    EXCEPTION WHEN OTHERS THEN
      v_profile := NULL;
    END;

    IF v_profile IS NOT NULL THEN
      v_new_name := NULLIF(btrim(COALESCE(v_profile->>'name', v_profile->>'pushname', v_profile->>'pushName', '')), '');
      -- Ignora nomes genéricos/da própria instância (mesmo guard do webhook)
      IF v_new_name IS NOT NULL AND v_new_name ILIKE 'contato (%' THEN
        v_new_name := NULL;
      END IF;
      IF v_new_name IS NOT NULL AND v_new_name ILIKE 'fourlab nutri%' THEN
        v_new_name := NULL;
      END IF;
    END IF;

    IF v_new_name IS NOT NULL THEN
      UPDATE public.contacts
         SET name = v_new_name
       WHERE id = r.id
         AND name LIKE 'Contato (%';
      IF FOUND THEN
        v_updated := v_updated + 1;
        RAISE NOTICE 'Atualizado % -> %', r.name, v_new_name;
      END IF;
    ELSE
      v_kept := v_kept + 1;
    END IF;
  END LOOP;

  RAISE NOTICE 'Enriquecimento concluido. Atualizados: %, mantidos como placeholder: %', v_updated, v_kept;
END $$;
