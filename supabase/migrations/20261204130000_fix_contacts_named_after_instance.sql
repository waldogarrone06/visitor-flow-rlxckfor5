-- Reparo de dados: contatos (leads) criados pelo whatsapp-webhook com o nome de
-- exibição da instância WhatsApp ("Fourlab Nutrição") em vez do nome do cliente.
-- Causa: em mensagens fromMe o pushName do evento é o display name da instância,
-- e o webhook gravava esse valor como nome do contato.
--
-- Correção: substitui o nome por uma das opções, nesta ordem:
--   1. pushName de uma mensagem INBOUND real (fromMe=false) do mesmo JID na
--      whatsapp_events (o nome real do cliente no WhatsApp);
--   2. senão, placeholder neutro "Contato (<telefone>)".
-- O nome do prescritor em public.profiles NÃO é alterado.
-- Idempotente: só afeta linhas cujo nome ainda casa com o padrão problemático.

-- 1) Com pushName real conhecido de evento inbound
UPDATE public.contacts c
SET name = i.pushname
FROM (
  SELECT DISTINCT ON (we.remote_jid)
    we.remote_jid,
    we.message->'data'->>'pushName' AS pushname
  FROM public.whatsapp_events we
  WHERE we.message_type = 'messages.upsert'
    AND we.message->'data'->'key'->>'fromMe' = 'false'
    AND coalesce(nullif(btrim(we.message->'data'->>'pushName'), ''), '') <> ''
    AND we.remote_jid ~ '^[0-9]+$'
  ORDER BY we.remote_jid, we.created_at DESC
) i
WHERE i.remote_jid = c.phone
  AND regexp_replace(lower(btrim(c.name)), '\s+', ' ', 'g') IN (
    'fourlab nutricao', 'fourlab nutrição', 'fourlab nutri'
  )
  AND btrim(i.pushname) <> '';

-- 2) Sem pushName conhecido: placeholder neutro
UPDATE public.contacts c
SET name = 'Contato (' || c.phone || ')'
WHERE regexp_replace(lower(btrim(c.name)), '\s+', ' ', 'g') IN (
  'fourlab nutricao', 'fourlab nutrição', 'fourlab nutri'
);
