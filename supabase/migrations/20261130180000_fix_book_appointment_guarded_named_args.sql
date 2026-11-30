-- ============================================================
-- Correção do bug "Não foi possível concluir o agendamento"
-- (rotina do prescritor / agendamento público).
--
-- CAUSA RAIZ: book_appointment_guarded (20261118160000) delegava à
-- book_appointment com 22 argumentos POSICIONAIS, mas a assinatura
-- real da book_appointment (20261116183000, mantida em
-- 20261116220000) tem 23 parâmetros: existe p_appointment_type
-- entre p_patients_per_month e p_max_capacity. Na chamada posicional
-- o inteiro da capacidade caía em p_appointment_type (text) e o
-- Postgres rejeitava a chamada por incompatibilidade de tipos
-- (function ... is not unique / no function matches / invalid input)
-- em TODO agendamento com CPF → create-booking respondia 400 com a
-- mensagem genérica "Não foi possível concluir o agendamento".
--
-- FIX: delegação com ARGUMENTOS NOMEADOS (p_param => valor), imune
-- a ordem e à diferença de quantidade de parâmetros. O corpo da
-- guarda de CPF (visita em aberto, bloqueio 30 dias, sentinela
-- 1970-01-01) permanece idêntico ao leia-me "Remarcar visita por
-- CPF". p_appointment_type não faz parte do fluxo da guarda → NULL.
-- ============================================================

CREATE OR REPLACE FUNCTION public.book_appointment_guarded(
  p_user_id uuid,
  p_appointment_date date,
  p_start_time text,
  p_end_time text,
  p_status text,
  p_client_name text DEFAULT NULL,
  p_client_email text DEFAULT NULL,
  p_client_phone text DEFAULT NULL,
  p_client_document text DEFAULT NULL,
  p_specialty text DEFAULT NULL,
  p_professional_id text DEFAULT NULL,
  p_clinic_cep text DEFAULT NULL,
  p_clinic_address text DEFAULT NULL,
  p_clinic_number text DEFAULT NULL,
  p_clinic_neighborhood text DEFAULT NULL,
  p_clinic_complement text DEFAULT NULL,
  p_clinic_city text DEFAULT NULL,
  p_clinic_state text DEFAULT NULL,
  p_instagram text DEFAULT NULL,
  p_patients_per_month text DEFAULT NULL,
  p_max_capacity integer DEFAULT 10,
  p_lgpd_consent_at timestamptz DEFAULT NULL
)
RETURNS public.appointments
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_digits text;
  v_today date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_release date;
BEGIN
  -- Guarda de CPF: só para visita REAL (captura de lead 1970-01-01 passa).
  IF p_appointment_date IS NOT NULL AND p_appointment_date <> DATE '1970-01-01' THEN
    v_digits := public.cpf_digits(p_client_document);
    IF v_digits IS NOT NULL THEN
      PERFORM pg_advisory_xact_lock(hashtext('cpf:' || p_user_id::text || ':' || v_digits));

      -- Visita futura em aberto OU passada não realizada: NÃO cria linha
      -- nova — o visitante deve remarcar a existente.
      IF EXISTS (
        SELECT 1
        FROM public.appointments a
        WHERE a.user_id = p_user_id
          AND public.cpf_digits(a.client_document) = v_digits
          AND a.appointment_date <> DATE '1970-01-01'
          AND NOT (coalesce(a.start_time, '') = '00:00' AND coalesce(a.end_time, '') = '00:00')
          AND lower(coalesce(a.status, '')) NOT LIKE 'cancel%'
          AND (a.status IS NULL OR lower(a.status) IN ('lead', 'scheduled'))
      ) THEN
        RAISE EXCEPTION 'CPF_HAS_OPEN_VISIT' USING ERRCODE = 'P0001';
      END IF;

      -- Visitou há < 30 dias: bloqueado até data + 30
      SELECT a.appointment_date INTO v_release
      FROM public.appointments a
      WHERE a.user_id = p_user_id
        AND public.cpf_digits(a.client_document) = v_digits
        AND a.appointment_date < v_today
        AND a.appointment_date <> DATE '1970-01-01'
        AND NOT (coalesce(a.start_time, '') = '00:00' AND coalesce(a.end_time, '') = '00:00')
        AND lower(coalesce(a.status, '')) IN (
          'realizada', 'realizado', 'completed', 'concluida', 'concluída',
          'concluído', 'done', 'attended'
        )
      ORDER BY a.appointment_date DESC
      LIMIT 1;

      IF v_release IS NOT NULL AND v_release >= v_today - 30 THEN
        RAISE EXCEPTION 'CPF_BLOCKED_30D:%', to_char(v_release + 30, 'DD/MM/YYYY')
          USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;

  -- FIX: delegação por NOME (não posicional) — a book_appointment tem
  -- p_appointment_type entre p_patients_per_month e p_max_capacity; na
  -- chamada posicional antiga o inteiro da capacidade caía num parâmetro
  -- text e TODA reserva falhava.
  RETURN public.book_appointment(
    p_user_id => p_user_id,
    p_appointment_date => p_appointment_date,
    p_start_time => p_start_time,
    p_end_time => p_end_time,
    p_status => p_status,
    p_client_name => p_client_name,
    p_client_email => p_client_email,
    p_client_phone => p_client_phone,
    p_client_document => p_client_document,
    p_specialty => p_specialty,
    p_professional_id => p_professional_id,
    p_clinic_cep => p_clinic_cep,
    p_clinic_address => p_clinic_address,
    p_clinic_number => p_clinic_number,
    p_clinic_neighborhood => p_clinic_neighborhood,
    p_clinic_complement => p_clinic_complement,
    p_clinic_city => p_clinic_city,
    p_clinic_state => p_clinic_state,
    p_instagram => p_instagram,
    p_patients_per_month => p_patients_per_month,
    p_appointment_type => NULL,
    p_max_capacity => p_max_capacity,
    p_lgpd_consent_at => p_lgpd_consent_at
  );
END;
$$;

-- Grants idênticos aos já vigentes (service_role apenas).
REVOKE ALL ON FUNCTION public.book_appointment_guarded(uuid, date, text, text, text, text, text, text, text, text, text, text, text, text, text, text, text, text, text, text, integer, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.book_appointment_guarded(uuid, date, text, text, text, text, text, text, text, text, text, text, text, text, text, text, text, text, text, text, integer, timestamptz) TO service_role;
