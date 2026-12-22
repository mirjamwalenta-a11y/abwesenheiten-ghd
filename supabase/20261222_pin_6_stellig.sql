-- ════════════════════════════════════════════════════════════
--  A Great Hair Day · Abwesenheiten + Zeitverwaltung
--  Neue PINs mit 6 Ziffern, sanfter Umstieg
--
--  * Bestehende 4-stellige PINs funktionieren weiter (Handy und Stempel-Tablet),
--    bis die Person eine neue hat. Niemand wird ausgesperrt.
--  * Neue PINs haben immer 6 Ziffern; 111111, 123456, 121212 usw. sind gesperrt.
--  * abw_eigene_pin_setzen(alt, neu): Jede Person ändert ihre eigene PIN selbst.
--    Die alte wird am Server geprüft, 5 Fehlversuche = 15 Minuten Sperre.
--  * abw_pin_offen(): Nur die Chefin sieht, wer noch eine alte PIN hat.
--  * abw_team.pin (Klartext, wird für den Login nicht gebraucht) wird beim
--    Setzen einer neuen PIN geleert und nicht mehr neu befüllt.
--
--  Im Supabase SQL-Editor ausführen. Nichts einzutragen. Eine Transaktion,
--  mehrfach ausführbar. Voraussetzung: login_konto_sync.sql und
--  zeitverwaltung_schritt2_teilA.sql sind gelaufen.
-- ════════════════════════════════════════════════════════════
BEGIN;

DO $pruef$ BEGIN
  IF to_regprocedure('public.abw__login_schreiben(text,text)') IS NULL
     OR to_regprocedure('public.abw_current_person_id()') IS NULL
     OR to_regprocedure('public.zeit__pin_ok(text,text)') IS NULL
     OR to_regclass('public.zeit_pin_versuche') IS NULL THEN
    RAISE EXCEPTION 'Abbruch: Es fehlt eine frühere Datenbank-Änderung. Bitte Claude Bescheid geben.';
  END IF;
END $pruef$;

ALTER TABLE public.abw_team ALTER COLUMN pin DROP NOT NULL;
ALTER TABLE public.abw_team ADD COLUMN IF NOT EXISTS pin_6_seit timestamptz;

-- ── 1. Neue PINs: 6 Ziffern, nicht zu leicht ──
CREATE OR REPLACE FUNCTION public.abw__pin_pruefen(p_pin text) RETURNS void
LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $f$
BEGIN
  IF p_pin IS NULL OR p_pin !~ '^[0-9]{6}$' THEN RAISE EXCEPTION 'PIN muss 6 Ziffern haben.'; END IF;
  IF p_pin ~ '^(.)\1{5}$' OR p_pin ~ '^(..)\1\1$' OR p_pin ~ '^(...)\1$'
     OR position(p_pin IN '01234567890') > 0 OR position(p_pin IN '09876543210') > 0 THEN
    RAISE EXCEPTION 'Diese PIN ist zu leicht zu erraten. Bitte eine andere wählen.';
  END IF;
END $f$;

CREATE OR REPLACE FUNCTION public.abw__login_schreiben(p_email text, p_pin text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $f$
DECLARE v_id uuid;
BEGIN
  PERFORM public.abw__pin_pruefen(p_pin);

  SELECT id INTO v_id FROM auth.users WHERE lower(email) = p_email;
  IF v_id IS NOT NULL THEN
    UPDATE auth.users
       SET encrypted_password = crypt(p_pin || '-ghd', gen_salt('bf')),
           email_confirmed_at = COALESCE(email_confirmed_at, now()),
           updated_at = now()
     WHERE id = v_id;
    RETURN;
  END IF;

  v_id := gen_random_uuid();
  -- Die Token-Spalten müssen '' statt NULL sein, sonst scheitert der Login in Supabase Auth.
  INSERT INTO auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                          confirmation_token, recovery_token, email_change_token_new, email_change)
  VALUES ('00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated', p_email,
          crypt(p_pin || '-ghd', gen_salt('bf')), now(),
          '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now(),
          '', '', '', '');
  INSERT INTO auth.identities (id, user_id, provider_id, provider, identity_data, last_sign_in_at, created_at, updated_at)
  VALUES (gen_random_uuid(), v_id, v_id::text, 'email',
          jsonb_build_object('sub', v_id::text, 'email', p_email, 'email_verified', true),
          now(), now(), now());
END $f$;

-- ── 2. Chefin setzt eine PIN (Einstellungen → Personen) ──
CREATE OR REPLACE FUNCTION public.abw_login_setzen(p_person text, p_pin text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
DECLARE v_name text;
BEGIN
  IF NOT abw_is_owner() THEN RAISE EXCEPTION 'Nur die Chefin darf Logins einrichten.'; END IF;
  SELECT name INTO v_name FROM abw_team WHERE id = p_person AND ausgeschieden_am IS NULL;
  IF v_name IS NULL THEN RAISE EXCEPTION 'Person nicht gefunden.'; END IF;
  PERFORM abw__login_schreiben(abw__login_email(v_name), p_pin);
  UPDATE abw_team SET pin = NULL, pin_6_seit = now() WHERE id = p_person;
END $f$;

-- ── 3. Jede Person ändert ihre eigene PIN ──
-- Gibt bei Fehlern {ok:false} zurück statt zu werfen, damit Fehlversuche gezählt bleiben.
CREATE OR REPLACE FUNCTION public.abw_eigene_pin_setzen(p_alt text, p_neu text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $f$
DECLARE v_id text := abw_current_person_id(); v_name text;
BEGIN
  SELECT name INTO v_name FROM abw_team WHERE id = v_id AND ausgeschieden_am IS NULL;
  IF v_name IS NULL THEN RETURN jsonb_build_object('ok', false, 'fehler', 'Bitte zuerst anmelden.'); END IF;
  IF (SELECT count(*) FROM zeit_pin_versuche
      WHERE person_id = v_id AND NOT ok AND am > now() - interval '15 minutes') >= 5 THEN
    RETURN jsonb_build_object('ok', false, 'fehler', 'Zu viele falsche PINs – bitte 15 Minuten warten');
  END IF;
  IF NOT zeit__pin_ok(v_id, p_alt) THEN
    INSERT INTO zeit_pin_versuche (person_id, ok) VALUES (v_id, false);
    RETURN jsonb_build_object('ok', false, 'fehler', 'Die bisherige PIN stimmt nicht.');
  END IF;
  BEGIN
    PERFORM abw__login_schreiben(abw__login_email(v_name), p_neu);
  EXCEPTION WHEN raise_exception THEN
    RETURN jsonb_build_object('ok', false, 'fehler', SQLERRM);
  END;
  UPDATE abw_team SET pin = NULL, pin_6_seit = now() WHERE id = v_id;
  RETURN jsonb_build_object('ok', true);
END $f$;

-- ── 4. Wer hat noch eine alte PIN? (nur Chefin) ──
CREATE OR REPLACE FUNCTION public.abw_pin_offen() RETURNS SETOF text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT name::text FROM abw_team
  WHERE abw_is_owner() AND ausgeschieden_am IS NULL AND pin_6_seit IS NULL ORDER BY name;
$f$;

-- ── 5. Stempel-Tablet: alte (4) und neue (6) PINs prüfen ──
CREATE OR REPLACE FUNCTION public.zeit__pin_ok(p_person text, p_pin text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $f$
DECLARE v_hash text;
BEGIN
  SELECT u.encrypted_password INTO v_hash
  FROM abw_team t JOIN auth.users u
    ON u.email = lower(replace(trim(t.name), ' ', '.')) || '.abwesenheit@greathairday.at'
  WHERE t.id = p_person AND t.ausgeschieden_am IS NULL;
  RETURN coalesce(v_hash IS NOT NULL AND p_pin ~ '^([0-9]{4}|[0-9]{6})$' AND v_hash = crypt(p_pin || '-ghd', v_hash), false);
END $f$;

REVOKE ALL ON FUNCTION public.abw__pin_pruefen(text), public.abw__login_schreiben(text, text),
  public.zeit__pin_ok(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.abw_login_setzen(text, text), public.abw_eigene_pin_setzen(text, text),
  public.abw_pin_offen() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.abw_login_setzen(text, text), public.abw_eigene_pin_setzen(text, text),
  public.abw_pin_offen() TO authenticated;

COMMIT;

-- ── Kontrolle ──
SELECT CASE WHEN
      has_function_privilege('authenticated', 'public.abw_eigene_pin_setzen(text,text)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.abw_eigene_pin_setzen(text,text)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.abw_login_setzen(text,text)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.abw_pin_offen()', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.abw__login_schreiben(text,text)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.zeit__pin_ok(text,text)', 'EXECUTE')
  AND NOT has_column_privilege('authenticated', 'public.abw_team', 'pin', 'SELECT')
  THEN 'ALLES OK' ELSE 'NICHT OK - bitte Claude Bescheid geben' END AS ergebnis;
