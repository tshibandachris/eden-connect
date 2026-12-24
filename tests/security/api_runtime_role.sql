-- Vérifie le rôle runtime de l'API et l'absence de privilèges de contournement.
DO $test$
DECLARE
  v_role record;
BEGIN
  SELECT rolcanlogin, rolinherit, rolsuper, rolbypassrls
    INTO v_role
  FROM pg_catalog.pg_roles
  WHERE rolname = 'eden_api';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'eden_api absent';
  END IF;
  IF NOT v_role.rolcanlogin OR v_role.rolinherit OR v_role.rolsuper OR v_role.rolbypassrls THEN
    RAISE EXCEPTION 'eden_api doit être LOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS';
  END IF;
  IF NOT pg_catalog.pg_has_role('eden_api', 'eden_app', 'MEMBER') THEN
    RAISE EXCEPTION 'eden_api doit être membre de eden_app';
  END IF;
END
$test$;
