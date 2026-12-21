-- ============================================================================
-- commissions-kora-cds2.sql  (21/12/2026, v1)
-- Commissions : le KPI « CDS2 sous 7 jours » est désormais calculé depuis
-- KORA (gold.kora_contrats), au lieu d'être saisi dans commissions.saisies.
-- À exécuter dans pgAdmin, sur DELTA, APRÈS gold/kora_views.sql.
-- Une saisie existante pour le même mois garde la priorité (novembre).
-- ============================================================================

SET lock_timeout = '60s';
BEGIN;

-- Clé de rapprochement des noms : minuscules, sans accents, mots triés
-- (« Yao Axelle » = « Axelle Yao »).
CREATE OR REPLACE FUNCTION commissions.cle_nom(p text)
RETURNS text
LANGUAGE sql IMMUTABLE AS $f$
    SELECT string_agg(m, ' ' ORDER BY m)
    FROM regexp_split_to_table(
           lower(translate(COALESCE(p, ''), 'ÀÂÄÉÈÊËÎÏÔÖÙÛÜÇàâäéèêëîïôöùûüç',
                                            'AAAEEEEIIOOUUUCaaaeeeeiioouuuc')),
           '[^a-z]+') AS m
    WHERE m <> ''
$f$;

CREATE OR REPLACE FUNCTION commissions.calculer(p_mois date DEFAULT CURRENT_DATE)
RETURNS integer
LANGUAGE plpgsql AS $f$
DECLARE
    v_mois   date := date_trunc('month', p_mois)::date;
    v_fin    date := (date_trunc('month', p_mois) + interval '1 month')::date;
    v_arrete date;
    n        integer;
BEGIN
    SELECT LEAST(v_fin - 1, max(snapshot_date)::date) INTO v_arrete FROM gold.unified_daily_snapshot;

    -- contrats du périmètre : PAYG, hors Hotspot, hors ZECI
    DROP TABLE IF EXISTS t_contrats;
    CREATE TEMP TABLE t_contrats AS
    SELECT contract_number AS numero_contrat, entite, categorie, registration_date::date AS date_activation
    FROM gold.unified_contracts
    WHERE categorie IN ('upya_tevia', 'surge_tevia', 'upya_greeno')
      AND deal_type = 'PAYG'
      AND product_name NOT ILIKE '%hotspot%'
      AND product_name NOT ILIKE 'Z90%';

    -- membres de chaque périmètre : portefeuilles d'agents, catégories, entité
    DROP TABLE IF EXISTS t_membres;
    CREATE TEMP TABLE t_membres AS
    SELECT entite, cle, numero_contrat FROM commissions.v_portefeuilles WHERE mois = v_mois
    UNION ALL SELECT entite, categorie, numero_contrat FROM t_contrats
    UNION ALL SELECT entite, 'entite', numero_contrat FROM t_contrats;
    CREATE INDEX ON t_membres (numero_contrat);
    ANALYZE t_membres;

    -- encaissé du mois : recharges et soldes, sans acomptes ni paiements à ignorer
    DROP TABLE IF EXISTS t_encaisse;
    CREATE TEMP TABLE t_encaisse AS
    SELECT contract_number AS numero_contrat, sum(amount) AS montant
    FROM gold.upya_transactions
    WHERE payment_date >= v_mois AND payment_date < v_fin
      AND NOT COALESCE(ignore_payment, false)
      AND payment_code IN ('PAYMENT_SUCCESS', 'INCOMPLETE_PAYMENT', 'FINAL_PAYMENT')
    GROUP BY 1;

    -- état du portefeuille à l'arrêté
    DROP TABLE IF EXISTS t_photo;
    CREATE TEMP TABLE t_photo AS
    SELECT contract_number AS numero_contrat, contract_status, remaining_debt,
           COALESCE(consecutive_locked_days, 0) AS jours_bloque, repossession_date,
           registration_date::date AS date_activation,
           (COALESCE(total_paid, 0) - COALESCE(upfront_payment, 0) < COALESCE(monthly_payment, 0)) AS sans_premier_paiement
    FROM gold.unified_daily_snapshot
    WHERE snapshot_date = v_arrete AND entite IN ('tevia', 'greeno');

    -- statut au jour anniversaire des cohortes activées 3 et 2 mois plus tôt
    DROP TABLE IF EXISTS t_anniversaire;
    CREATE TEMP TABLE t_anniversaire AS
    SELECT c.numero_contrat, k.kpi, s.contract_status
    FROM t_contrats c
    CROSS JOIN (VALUES ('a_jour_3m', 3), ('a_jour_2m', 2)) k(kpi, n)
    JOIN gold.unified_daily_snapshot s
      ON s.contract_number = c.numero_contrat
     AND s.snapshot_date = (c.date_activation + make_interval(months => k.n))::date
    WHERE c.date_activation >= v_mois - make_interval(months => k.n)
      AND c.date_activation <  v_mois - make_interval(months => k.n - 1);

    DELETE FROM commissions.kpi_delta WHERE mois = v_mois;

    -- PAR 30, créances > 90 jours, FPD
    INSERT INTO commissions.kpi_delta (mois, entite, cle, kpi, numerateur, denominateur, arrete)
    SELECT v_mois, x.entite, x.cle, k.kpi,
           CASE k.kpi WHEN 'par30' THEN x.e30 + x.repris
                      WHEN 'creances_90j' THEN x.e90 + x.repris
                      ELSE x.efpd END,
           CASE k.kpi WHEN 'fpd' THEN x.e0_120 ELSE x.actif + x.repris END,
           v_arrete
    FROM (
        SELECT m.entite, m.cle,
            COALESCE(sum(p.remaining_debt) FILTER (WHERE p.contract_status IN ('ENABLED', 'LOCKED')), 0) AS actif,
            COALESCE(sum(p.remaining_debt) FILTER (WHERE p.contract_status = 'REPOSSESSED' AND p.repossession_date >= v_mois), 0) AS repris,
            COALESCE(sum(p.remaining_debt) FILTER (WHERE p.contract_status = 'LOCKED' AND p.jours_bloque > 30), 0) AS e30,
            COALESCE(sum(p.remaining_debt) FILTER (WHERE p.contract_status = 'LOCKED' AND p.jours_bloque > 90), 0) AS e90,
            COALESCE(sum(p.remaining_debt) FILTER (WHERE p.contract_status IN ('ENABLED', 'LOCKED') AND p.jours_bloque <= 120), 0) AS e0_120,
            COALESCE(sum(p.remaining_debt) FILTER (WHERE p.contract_status IN ('ENABLED', 'LOCKED') AND p.jours_bloque <= 120
                                                     AND p.date_activation <= v_arrete - 30 AND p.sans_premier_paiement), 0) AS efpd
        FROM t_membres m JOIN t_photo p ON p.numero_contrat = m.numero_contrat
        GROUP BY 1, 2
    ) x
    CROSS JOIN (VALUES ('par30'), ('creances_90j'), ('fpd')) k(kpi);

    -- à jour 3 mois et 2 mois après installation
    INSERT INTO commissions.kpi_delta (mois, entite, cle, kpi, numerateur, denominateur, arrete)
    SELECT v_mois, m.entite, m.cle, a.kpi,
           count(*) FILTER (WHERE a.contract_status IN ('ENABLED', 'PAID_OFF')), count(*), v_arrete
    FROM t_membres m JOIN t_anniversaire a ON a.numero_contrat = m.numero_contrat
    GROUP BY 1, 2, 3, 4;

    -- cash collection : encaissé / objectif du mois
    INSERT INTO commissions.kpi_delta (mois, entite, cle, kpi, numerateur, denominateur, arrete)
    SELECT v_mois, o.entite, o.cle, 'cash_collection',
           COALESCE((SELECT sum(e.montant) FROM t_membres m JOIN t_encaisse e ON e.numero_contrat = m.numero_contrat
                     WHERE m.entite = o.entite AND m.cle = o.cle), 0),
           o.objectif, v_arrete
    FROM commissions.v_objectifs o
    WHERE o.mois = v_mois;

    -- CDS2 sous 7 jours depuis KORA (règles Lucien) : par analyste et pour
    -- l'entité, sur les deposits complets du mois. Le nom de l'analyste KORA
    -- est rapproché du nom du bénéficiaire, mots dans n'importe quel ordre.
    IF to_regclass('gold.kora_contrats') IS NOT NULL THEN
        INSERT INTO commissions.kpi_delta (mois, entite, cle, kpi, numerateur, denominateur, arrete)
        SELECT v_mois, 'tevia', COALESCE(b.nom, k.analyste), 'cds2_7j',
               count(*) FILTER (WHERE k.cds2_sous_7j), count(*), v_arrete
        FROM gold.kora_contrats k
        LEFT JOIN commissions.beneficiaires b
          ON b.mois = v_mois AND b.entite = 'tevia'
         AND commissions.cle_nom(b.nom) = commissions.cle_nom(k.analyste)
        WHERE k.entite = 'tevia' AND k.cds2
          AND k.date_deposit_complet >= v_mois AND k.date_deposit_complet < v_fin
        GROUP BY 3
        UNION ALL
        SELECT v_mois, 'tevia', 'entite', 'cds2_7j',
               count(*) FILTER (WHERE k.cds2_sous_7j), count(*), v_arrete
        FROM gold.kora_contrats k
        WHERE k.entite = 'tevia' AND k.cds2
          AND k.date_deposit_complet >= v_mois AND k.date_deposit_complet < v_fin
        HAVING count(*) > 0;
    END IF;

    SELECT count(*) INTO n FROM commissions.kpi_delta WHERE mois = v_mois;
    RETURN n;
END
$f$;


COMMIT;

-- Recalcul de décembre, puis contrôle : CDS2 par analyste
SELECT commissions.calculer(DATE '2026-12-01');
SELECT cle, numerateur AS sous_7j, denominateur AS cds2, round(numerateur / NULLIF(denominateur, 0), 4) AS taux
FROM commissions.kpi_delta
WHERE mois = DATE '2026-12-01' AND kpi = 'cds2_7j' ORDER BY cle;
