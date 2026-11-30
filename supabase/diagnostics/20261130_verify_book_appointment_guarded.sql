-- ============================================================
-- Diagnóstico pós-fix: book_appointment_guarded × book_appointment
-- (bug "não foi possível concluir o agendamento" — v0.0.450+)
--
-- ESTADO CONFIRMADO AO VIVO (pg_proc, 2026-11-30):
--   book_appointment: 23 parâmetros, com p_appointment_type (text)
--     ENTRE p_patients_per_month e p_max_capacity:
--     ... p_patients_per_month text, p_appointment_type text,
--         p_max_capacity integer, p_lgpd_consent_at timestamptz
--   book_appointment_guarded (após migration 20261130180000):
--     22 parâmetros (sem p_appointment_type) e delegação POR NOME
--     (p_param => valor) — imune à diferença de ordem/quantidade.
--
-- A chamada posicional antiga (22 args) fazia o inteiro da
-- capacidade cair em p_appointment_type (text) → o Postgres
-- rejeitava TODA reserva com CPF → erro genérico 400.
--
-- COMO USAR: rode os blocos abaixo no SQL editor (service_role).
-- O teste de fumaça usa BEGIN/ROLLBACK — nada persiste.
-- ============================================================

-- 1) Assinatura real (deve listar 23 p_* em book_appointment,
--    com p_appointment_type entre p_patients_per_month e p_max_capacity):
SELECT proname,
       array_length(proargnames, 1) AS nargs,
       array_to_string(proargnames, ', ') AS args
FROM pg_proc
WHERE proname IN ('book_appointment', 'book_appointment_guarded');

-- 2) Guarded delega por NOME? (deve conter 'p_appointment_type => NULL')
SELECT pg_get_functiondef(oid) LIKE '%p_appointment_type => NULL%' AS delegates_by_name,
       pg_get_functiondef(oid) LIKE '%p_user_id => p_user_id%' AS named_call
FROM pg_proc
WHERE proname = 'book_appointment_guarded';

-- 3) Teste de fumaça (ROLLBACK — nada sobra no banco).
--    Troque <USER_UUID> por um userId real de prescritor e ajuste a data
--    para um dia/horário LIVRE da agenda dele.
-- BEGIN;
-- SELECT * FROM public.book_appointment_guarded(
--   '<USER_UUID>'::uuid,
--   DATE '2099-01-15',
--   '10:00', '11:00',
--   'scheduled',
--   'TESTE QA Diagnostico', 'teste-qa@example.com', '11999999999',
--   '111.444.777-35', 'Teste', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
--   NULL, NULL, 10, NULL
-- );
-- ROLLBACK;

-- 4) Casos que DEVEM recusar (também com ROLLBACK):
--    a) CPF com visita em aberto → 'CPF_HAS_OPEN_VISIT'
--    b) CPF realizado < 30 dias  → 'CPF_BLOCKED_30D:DD/MM/YYYY'
--    c) slot com 10 reservas ativas → 'CAPACITY_EXCEEDED'
--    (a mensagem do erro vem no campo `message` da exceção P0001)
