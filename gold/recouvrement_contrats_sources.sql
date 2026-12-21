-- ============================================================================
-- recouvrement-contrats-sources.sql  (21/12/2026, v3 : remplacement des vues malgré les lectures de l'app) — URGENCE apps AppSheet
--
-- Constat (21/12, 10h45) : les vues lues par les apps de recouvrement
-- contrats_tevia, contrats_greeno et liste_greeno_mois joignent
-- gold.unified_contracts_calc, la vue qui recalcule TOUS les contrats
-- (UPYA + SURGE, ~95 000) à chaque lecture. Chaque synchronisation d'un agent
-- coûte 1 à 2 minutes de calcul ; avec plusieurs agents en même temps, le
-- serveur sature (erreur « could not resize shared memory segment »).
--
-- Correctif : les colonnes utilisées par ces vues sont copiées dans une table,
-- recouvrement.contrats_sources, limitée aux contrats attribués aux agents
-- (TEVIA et GREENO, tous les mois). Les trois vues lisent cette table au lieu
-- de la vue de calcul. La table est rafraîchie par
-- recouvrement.rafraichir_sources(), à appeler juste avant
-- recouvrement.rafraichir() dans le pipeline (même fraîcheur qu'aujourd'hui :
-- recouvrement.contrats n'est, lui aussi, rafraîchi que par le pipeline).
--
-- À exécuter dans pgAdmin, sur DELTA, en une fois. Durée : 1 à 3 minutes
-- (un seul calcul de unified_contracts_calc).
-- ============================================================================

-- Ferme une transaction restée ouverte par une exécution précédente en échec
-- (sinon : « current transaction is aborted »). Sans effet sinon.
ROLLBACK;

SET lock_timeout = '60s';
SET statement_timeout = '15min';

BEGIN;

-- 1. Table et fonction de rafraîchissement
CREATE TABLE IF NOT EXISTS recouvrement.contrats_sources AS
SELECT g.contract_number, g.client_number, g.customer_name, g.phone_number, g.phone_number_2,
       g.agent_number, g.agent_name, g.product_name, g.asset_number, g.region,
       g.registration_date, g.contract_status, g.total_contract_value, g.upfront_payment,
       g.monthly_payment, g.total_paid, g.remaining_debt, g.paid_off_date, g.repossession_date
FROM gold.unified_contracts_calc g
WHERE false;

ALTER TABLE recouvrement.contrats_sources DROP CONSTRAINT IF EXISTS contrats_sources_pkey;
ALTER TABLE recouvrement.contrats_sources ADD CONSTRAINT contrats_sources_pkey PRIMARY KEY (contract_number);

CREATE OR REPLACE FUNCTION recouvrement.rafraichir_sources()
RETURNS integer
LANGUAGE plpgsql AS $f$
DECLARE n integer;
BEGIN
    CREATE TEMP TABLE IF NOT EXISTS t_sources_cibles (numero_contrat text PRIMARY KEY) ON COMMIT DROP;
    TRUNCATE t_sources_cibles;
    INSERT INTO t_sources_cibles
    SELECT numero_contrat FROM recouvrement.attribution_tevia
    UNION
    SELECT numero_contrat FROM recouvrement.attribution_greeno;

    DELETE FROM recouvrement.contrats_sources;
    INSERT INTO recouvrement.contrats_sources
    SELECT DISTINCT ON (g.contract_number)
           g.contract_number, g.client_number, g.customer_name, g.phone_number, g.phone_number_2,
           g.agent_number, g.agent_name, g.product_name, g.asset_number, g.region,
           g.registration_date, g.contract_status, g.total_contract_value, g.upfront_payment,
           g.monthly_payment, g.total_paid, g.remaining_debt, g.paid_off_date, g.repossession_date
    FROM gold.unified_contracts_calc g
    JOIN t_sources_cibles t ON t.numero_contrat = g.contract_number;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END
$f$;

SELECT recouvrement.rafraichir_sources() AS contrats_copies;

GRANT SELECT ON recouvrement.contrats_sources TO lucien;

COMMIT;

-- 2. Les trois vues lisent la table au lieu de la vue de calcul.
--    Les lectures de l'app tiennent la vue pendant 1 à 2 minutes et AppSheet
--    relance aussitôt : à chaque essai, on arrête les lectures qui tiennent
--    la vue et on prend le verrou dans la foulée (jusqu'à 30 essais de 3 s).
BEGIN;
DO $do$
DECLARE
    v text;
    d text;
    n int;
    essai int;
BEGIN
    FOREACH v IN ARRAY ARRAY['recouvrement.contrats_tevia', 'recouvrement.contrats_greeno',
                             'recouvrement.liste_greeno_mois'] LOOP
        d := pg_get_viewdef(v::regclass, true);
        n := (SELECT count(*) FROM regexp_matches(d, 'gold\.unified_contracts_calc g\M', 'g'));
        IF n = 0 THEN
            RAISE NOTICE '% : déjà corrigée, rien à faire', v;
            CONTINUE;
        END IF;
        d := regexp_replace(d, 'gold\.unified_contracts_calc g\M', 'recouvrement.contrats_sources g', 'g');
        IF position('unified_contracts_calc' IN d) > 0 THEN
            RAISE EXCEPTION '% : autre usage de unified_contracts_calc, rien n''a changé', v;
        END IF;
        FOR essai IN 1..30 LOOP
            BEGIN
                PERFORM set_config('lock_timeout', '3s', true);
                -- arrêt de toutes les lectures de l'app (elles tiennent aussi les vues
                -- et tables lues par la vue), puis demande
                -- du verrou aussitôt : les lectures relancées par AppSheet se
                -- mettent en file derrière nous au lieu de passer devant
                PERFORM pg_terminate_backend(a.pid)
                FROM pg_stat_activity a
                WHERE a.usename = 'lucien' AND a.pid <> pg_backend_pid();
                EXECUTE 'LOCK TABLE ' || v || ' IN ACCESS EXCLUSIVE MODE';
                EXECUTE 'CREATE OR REPLACE VIEW ' || v || ' AS ' || rtrim(d, '; ' || chr(10));
                RAISE NOTICE '% : lit maintenant recouvrement.contrats_sources (essai %)', v, essai;
                EXIT;
            EXCEPTION WHEN lock_not_available THEN
                IF essai = 30 THEN RAISE; END IF;
            END;
        END LOOP;
    END LOOP;
END
$do$;

COMMIT;

-- ---------------------------------------------------------------------------
-- Contrôles (chaque lecture doit prendre quelques secondes, plus une minute)
-- ---------------------------------------------------------------------------
SELECT count(*) AS contrats_tevia FROM recouvrement.contrats_tevia;
SELECT count(*) AS contrats_greeno FROM recouvrement.contrats_greeno;
SELECT statut_liste, count(*) FROM recouvrement.contrats_greeno GROUP BY 1;
SELECT statut_liste, count(*) FROM recouvrement.contrats_tevia GROUP BY 1;
