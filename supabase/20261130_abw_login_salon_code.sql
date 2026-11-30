-- ════════════════════════════════════════════════════════════
--  Abwesenheiten / Zeitverwaltung: „Wer bist du?“-Liste nur mit Salon-Code
--  Projekt wrxlaltgtgkdomklgrlj.
--
--  Fund des wöchentlichen Außen-Checks (lernquiz.greathairday, Issue #290,
--  2026-11-30): abw_team_login (Name und Rolle aller aktiven Mitarbeitenden)
--  war mit dem öffentlichen anon-Key für jede:n im Internet lesbar
--  (fix_abw_team_login_anon.sql). Die Liste wird vor dem Login gebraucht.
--
--  Neu:
--    * Salon-Code: wird einmal pro Gerät eingegeben; nur damit gibt der
--      Server die Namensliste heraus. Gespeichert wird nur ein Hash
--      (bcrypt), nie der Code selbst. Mindestens 8 Zeichen.
--    * abw_login_namen(p_code): liefert id, name, role der aktiven Personen,
--      wenn der Code stimmt; bei falschem Code eine leere Liste. Nach 30 Fehlversuchen in 15 Minuten sperrt sie
--      für alle 15 Minuten (gegen Durchprobieren).
--    * abw_salon_code_setzen(p_code): nur im SQL-Editor ausführbar (kein
--      Recht für anon/authenticated), zum ersten Setzen und zum Ändern.
--    * anon verliert das Leserecht auf abw_team und abw_team_login.
--
--  REIHENFOLGE (wichtig, damit sich niemand aussperrt):
--    1. App-Update (abwesenheiten.html, zeitverwaltung.html) mergen und ein
--       paar Tage warten, bis alle Geräte die neue Version haben. Die neue
--       Version kommt mit und ohne diese Datei zurecht.
--    2. Unten in Abschnitt 5 den eigenen Salon-Code eintragen.
--    3. Diese Datei im Supabase SQL-Editor ausführen.
--    4. Den Code den Mitarbeitenden sagen; jedes Gerät fragt einmal danach.
--
--  Mehrfach ausführbar (zum Ändern des Codes: nur Abschnitt 5 ausführen).
-- ════════════════════════════════════════════════════════════
begin;

do $pruef$ begin
  if to_regclass('public.abw_team') is null or to_regclass('public.abw_team_login') is null then
    raise exception 'Abbruch: abw_team oder abw_team_login fehlt – richtiges Supabase-Projekt?';
  end if;
end $pruef$;

create extension if not exists pgcrypto with schema extensions;

-- ── 1. Speicher für den Code-Hash und die Fehlversuche (keine App liest sie) ──
create table if not exists public.abw_salon_code (
  id           integer     primary key default 1 check (id = 1),
  code_hash    text        not null,
  geaendert_am timestamptz not null default now()
);
alter table public.abw_salon_code enable row level security;
revoke all on public.abw_salon_code from anon, authenticated;

create table if not exists public.abw_login_fehlversuche (
  zeit timestamptz not null default now()
);
alter table public.abw_login_fehlversuche enable row level security;
revoke all on public.abw_login_fehlversuche from anon, authenticated;

-- ── 2. Code setzen (nur SQL-Editor) ──
create or replace function public.abw_salon_code_setzen(p_code text)
returns void
language plpgsql
security definer
set search_path = public
as $fn$
begin
  if p_code is null or length(trim(p_code)) < 8 then
    raise exception 'Der Salon-Code braucht mindestens 8 Zeichen.';
  end if;
  if trim(p_code) = 'HIER-DEN-SALON-CODE-EINTRAGEN' then
    raise exception 'Bitte in Abschnitt 5 einen eigenen Salon-Code eintragen.';
  end if;
  insert into public.abw_salon_code (id, code_hash, geaendert_am)
  values (1, extensions.crypt(trim(p_code), extensions.gen_salt('bf')), now())
  on conflict (id) do update set code_hash = excluded.code_hash, geaendert_am = now();
end
$fn$;
revoke all on function public.abw_salon_code_setzen(text) from public, anon, authenticated;

-- ── 3. Namensliste nur mit richtigem Code ──
create or replace function public.abw_login_namen(p_code text)
returns setof public.abw_team_login
language plpgsql
security definer
set search_path = public
as $fn$
declare
  h text;
begin
  delete from public.abw_login_fehlversuche where zeit < now() - interval '1 day';
  if (select count(*) from public.abw_login_fehlversuche where zeit > now() - interval '15 minutes') >= 30 then
    raise exception 'zu_viele_versuche';
  end if;
  select code_hash into h from public.abw_salon_code where id = 1;
  if h is null then
    raise exception 'salon_code_nicht_eingerichtet';
  end if;
  if p_code is null or extensions.crypt(trim(p_code), h) <> h then
    -- kein raise: sonst würde der Fehlversuch mit zurückgerollt und nie gezählt.
    -- Falscher Code = leere Liste (das Team ist nie leer).
    insert into public.abw_login_fehlversuche default values;
    return;
  end if;
  return query select * from public.abw_team_login order by name;
end
$fn$;
revoke all on function public.abw_login_namen(text) from public;
grant execute on function public.abw_login_namen(text) to anon, authenticated;

-- ── 4. Namen nicht mehr ohne Code ──
drop policy if exists "abw_team_anon_login_view" on public.abw_team;
revoke all on public.abw_team from anon;        -- entzieht auch die Spaltenrechte (id, name, role)
revoke all on public.abw_team_login from anon;

-- ── 5. EIGENEN SALON-CODE EINTRAGEN (mindestens 8 Zeichen, nicht weitersagen) ──
select public.abw_salon_code_setzen('HIER-DEN-SALON-CODE-EINTRAGEN');

commit;

-- ── Kontrolle: erwartet anon_liest_team = false, anon_liest_liste = false,
--    namen_funktion = true, code_gesetzt = true ──
select
  has_table_privilege('anon', 'public.abw_team', 'SELECT')
    or has_any_column_privilege('anon', 'public.abw_team', 'SELECT')        as anon_liest_team,
  has_table_privilege('anon', 'public.abw_team_login', 'SELECT')            as anon_liest_liste,
  has_function_privilege('anon', 'public.abw_login_namen(text)', 'EXECUTE') as namen_funktion,
  exists (select 1 from public.abw_salon_code)                              as code_gesetzt;
