-- ============================================================================
-- commissions-automatisation.sql  (18/12/2026, v1)
-- Commissions Crédit & Recouvrement : calcul automatique dans DELTA.
-- À exécuter dans pgAdmin, sur DELTA, en une fois (bloc BEGIN … COMMIT).
--
-- Règles arrêtées le 18/12/2026 avec la directrice Crédit & Recouvrement :
--   * cash collection = encaissé du mois du portefeuille / objectif du mois
--     (recouvrement.objectifs_agents) ; avances comprises, acomptes exclus ;
--     recharges + soldes de contrats (FINAL_PAYMENT), paiements à ignorer exclus
--   * prorata : sous le seuil, 0 ; seuil atteint, montant × résultat plafonné
--     à 100 % pour un KPI « ≥ » ; montant entier pour un KPI « ≤ » respecté
--   * indicateurs de portefeuille arrêtés au dernier jour du mois
--   * PAR 30 / créances > 90 j : encours LOCKED depuis plus de 30 (90) jours,
--     contrats repris dans le mois réintégrés, sur l'encours actif
--   * FPD : encours des clients de plus de 30 jours qui n'ont pas payé en
--     entier leur 1re mensualité après l'acompte / encours actif 0 à 120 j
--   * à jour 3 mois (2 mois) : clients activés 3 (2) mois avant le mois
--     calculé, ENABLED ou PAID_OFF le jour anniversaire
--   * périmètre : PAYG, hors Hotspot, hors ZECI
--
-- Ce que DELTA ne sait pas encore calculer, à saisir dans commissions.saisies :
--   * CDS2 sous 7 jours (KORA n'est pas encore dans DELTA)
--   * réclamations résolues sous 5 jours ouvrés
--   * toute valeur à imposer (elle remplace le calcul DELTA du même KPI)
--
-- Recalcul : SELECT commissions.calculer_auto();   (à brancher sur le pipeline)
--            SELECT commissions.calculer('2026-12-01');  (un mois précis)
-- Lecture  : SELECT * FROM commissions.v_recap  WHERE mois = '2026-12-01';
--            SELECT * FROM commissions.v_calcul WHERE mois = '2026-12-01';
-- ============================================================================

SET lock_timeout = '60s';
SET statement_timeout = '5min';
BEGIN;

CREATE SCHEMA IF NOT EXISTS commissions;

-- ---------------------------------------------------------------------------
-- 1. Paramètres (tables modifiables)
-- ---------------------------------------------------------------------------

-- Barème : une ligne par poste et par KPI.
-- perimetre : 'portefeuille' (portefeuille de l'agent), 'personne' (valeur
-- saisie au nom du bénéficiaire), 'entite' (toute l'entité) ou une catégorie
-- ('upya_tevia', 'surge_tevia', 'upya_greeno').
CREATE TABLE IF NOT EXISTS commissions.bareme (
    entite     text    NOT NULL CHECK (entite IN ('tevia', 'greeno')),
    poste      text    NOT NULL,
    kpi        text    NOT NULL CHECK (kpi IN ('cash_collection', 'par30', 'creances_90j',
                                               'a_jour_3m', 'a_jour_2m', 'fpd',
                                               'cds2_7j', 'reclamations_5j')),
    libelle    text    NOT NULL,
    montant    numeric NOT NULL,
    sens       text    NOT NULL CHECK (sens IN ('≥', '≤')),
    seuil      numeric,             -- vide = cible non fixée, KPI non versé
    perimetre  text    NOT NULL,
    ordre      integer NOT NULL DEFAULT 0,
    PRIMARY KEY (entite, poste, kpi)
);

-- Bénéficiaires du mois. portefeuille = clé de l'agent dans
-- recouvrement.attribution_* et recouvrement.objectifs_agents
-- (nom pour TEVIA, code pour GREENO) ; vide pour les autres postes.
CREATE TABLE IF NOT EXISTS commissions.beneficiaires (
    mois         date NOT NULL,
    entite       text NOT NULL CHECK (entite IN ('tevia', 'greeno')),
    nom          text NOT NULL,
    poste        text NOT NULL,
    portefeuille text,
    PRIMARY KEY (mois, entite, nom)
);

-- Saisies : valeurs que DELTA ne calcule pas, ou qu'on décide d'imposer.
-- cle = clé de l'agent, nom du bénéficiaire, 'entite' ou une catégorie.
CREATE TABLE IF NOT EXISTS commissions.saisies (
    mois         date    NOT NULL,
    entite       text    NOT NULL CHECK (entite IN ('tevia', 'greeno')),
    cle          text    NOT NULL,
    kpi          text    NOT NULL,
    numerateur   numeric NOT NULL,
    denominateur numeric NOT NULL,
    source       text    NOT NULL,
    saisi_le     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (mois, entite, cle, kpi)
);

-- ---------------------------------------------------------------------------
-- 2. Barème TEVIA (Variable Crédit TEVIA) et directrice sur GREENO
-- ---------------------------------------------------------------------------
INSERT INTO commissions.bareme (entite, poste, kpi, libelle, montant, sens, seuil, perimetre, ordre) VALUES
 ('tevia', 'Agent recouvrement', 'cash_collection', 'Cash collection du portefeuille',            30000, '≥', 0.80, 'portefeuille', 1),
 ('tevia', 'Agent recouvrement', 'par30',           'PAR 30 du portefeuille',                     20000, '≤', 0.12, 'portefeuille', 2),
 ('tevia', 'Agent recouvrement', 'a_jour_3m',       'Clients à jour 3 mois après installation',   10000, '≥', 0.90, 'portefeuille', 3),
 ('tevia', 'Agent recouvrement', 'creances_90j',    'Créances > 90 jours',                        10000, '≤', 0.30, 'portefeuille', 4),
 ('tevia', 'Analyste crédit',    'cds2_7j',         'Validation des CDS2 sous 7 jours',           30000, '≥', 0.90, 'personne',     1),
 ('tevia', 'Analyste crédit',    'a_jour_2m',       'Clients à jour 2 mois après installation',   10000, '≥', 0.90, 'upya_tevia',   2),
 ('tevia', 'Analyste crédit',    'fpd',             'FPD',                                        20000, '≤', 0.03, 'upya_tevia',   3),
 ('tevia', 'Analyste crédit',    'cash_collection', 'Cash collection UPYA TEVIA',                 10000, '≥', 0.80, 'upya_tevia',   4),
 ('tevia', 'Directrice Crédit et Recouvrement', 'cds2_7j',         'Validation des Credit Scoring sous 7 jours', 20000, '≥', 0.90,       'entite', 1),
 ('tevia', 'Directrice Crédit et Recouvrement', 'a_jour_3m',       'Clients Current à M+3',                       35000, '≥', 0.81,       'entite', 2),
 ('tevia', 'Directrice Crédit et Recouvrement', 'par30',           'Client PAR > 30',                             40000, '≤', 0.12 / 0.9, 'entite', 3),
 ('tevia', 'Directrice Crédit et Recouvrement', 'fpd',             'Taux de clients FPD',                         15000, '≤', 0.03,       'entite', 4),
 ('tevia', 'Directrice Crédit et Recouvrement', 'cash_collection', 'Total cash collection',                       90000, '≥', 0.90,       'entite', 5),
 ('tevia', 'Coordinateur Crédit & Recouvrement', 'cash_collection', 'Cash collection TEVIA',                     60000, '≥', 0.80, 'entite', 1),
 ('tevia', 'Coordinateur Crédit & Recouvrement', 'par30',           'PAR 30 TEVIA',                              25000, '≤', 0.12, 'entite', 2),
 ('tevia', 'Coordinateur Crédit & Recouvrement', 'a_jour_3m',       'Clients à jour 3 mois après installation',  15000, '≥', 0.90, 'entite', 3),
 ('tevia', 'Coordinateur Crédit & Recouvrement', 'fpd',             'FPD',                                       10000, '≤', 0.03, 'entite', 4),
 ('tevia', 'Coordinateur Crédit & Recouvrement', 'creances_90j',    'Créances > 90 jours',                       10000, '≤', 0.30, 'entite', 5),
 ('tevia', 'Chef d’équipe Crédit', 'cash_collection', 'Cash collection de l’équipe',               35000, '≥', 0.80, 'entite', 1),
 ('tevia', 'Chef d’équipe Crédit', 'par30',           'PAR 30 de l’équipe',                        20000, '≤', 0.12, 'entite', 2),
 ('tevia', 'Chef d’équipe Crédit', 'a_jour_3m',       'Clients à jour 3 mois après installation',  10000, '≥', 0.90, 'entite', 3),
 ('tevia', 'Chef d’équipe Crédit', 'creances_90j',    'Créances > 90 jours',                       10000, '≤', 0.30, 'entite', 4),
 ('tevia', 'Customer Accounts & Complaints Officer', 'cash_collection', 'Cash collection TEVIA',                     20000, '≥', 0.80, 'entite', 1),
 ('tevia', 'Customer Accounts & Complaints Officer', 'par30',           'PAR 30 TEVIA',                              15000, '≤', 0.12, 'entite', 2),
 ('tevia', 'Customer Accounts & Complaints Officer', 'reclamations_5j', 'Réclamations résolues sous 5 jours ouvrés', 15000, '≥', 0.90, 'entite', 3),
 -- Directrice sur GREENO : même grille que sur TEVIA (à confirmer)
 ('greeno', 'Directrice Crédit et Recouvrement', 'cds2_7j',         'Validation des Credit Scoring sous 7 jours', 20000, '≥', 0.90,       'entite', 1),
 ('greeno', 'Directrice Crédit et Recouvrement', 'a_jour_3m',       'Clients Current à M+3',                       35000, '≥', 0.81,       'entite', 2),
 ('greeno', 'Directrice Crédit et Recouvrement', 'par30',           'Client PAR > 30',                             40000, '≤', 0.12 / 0.9, 'entite', 3),
 ('greeno', 'Directrice Crédit et Recouvrement', 'fpd',             'Taux de clients FPD',                         15000, '≤', 0.03,       'entite', 4),
 ('greeno', 'Directrice Crédit et Recouvrement', 'cash_collection', 'Total cash collection',                       90000, '≥', 0.90,       'entite', 5)
ON CONFLICT (entite, poste, kpi) DO NOTHING;

-- ---------------------------------------------------------------------------
-- 3. Bénéficiaires de novembre et décembre 2026
-- ---------------------------------------------------------------------------
INSERT INTO commissions.beneficiaires (mois, entite, nom, poste, portefeuille) VALUES
 ('2026-11-01', 'tevia', 'TRAORÉ Gnagalé',           'Agent recouvrement', 'TRAORÉ Gnagalé'),
 ('2026-11-01', 'tevia', 'COULIBALY Barakissa',      'Agent recouvrement', 'COULIBALY Barakissa'),
 ('2026-11-01', 'tevia', 'KONAN Amoin Ella Armelle', 'Agent recouvrement', 'KONAN Amoin Ella Armelle'),
 ('2026-11-01', 'tevia', 'KOUAMÉ Ama Kra Jessica',   'Agent recouvrement', 'KOUAMÉ Ama Kra Jessica'),
 ('2026-11-01', 'tevia', 'Danielle BLE',             'Agent recouvrement', 'Danielle BLE'),
 ('2026-11-01', 'tevia', 'Josue KOFFI',              'Agent recouvrement', 'Josue KOFFI'),
 ('2026-12-01', 'tevia', 'TRAORÉ Gnagalé',           'Agent recouvrement', 'TRAORÉ Gnagalé'),
 ('2026-12-01', 'tevia', 'COULIBALY Barakissa',      'Agent recouvrement', 'COULIBALY Barakissa'),
 ('2026-12-01', 'tevia', 'KONAN Amoin Ella Armelle', 'Agent recouvrement', 'KONAN Amoin Ella Armelle'),
 ('2026-12-01', 'tevia', 'KOUAMÉ Ama Kra Jessica',   'Agent recouvrement', 'KOUAMÉ Ama Kra Jessica'),
 ('2026-12-01', 'tevia', 'TRAORÉ Fatoumata',         'Agent recouvrement', 'TRAORÉ Fatoumata'),
 ('2026-12-01', 'tevia', 'YEO Sigata',               'Agent recouvrement', 'YEO Sigata'),
 ('2026-12-01', 'tevia', 'Danielle BLE',             'Agent recouvrement', 'Danielle BLE'),
 ('2026-12-01', 'tevia', 'Josue KOFFI',              'Agent recouvrement', 'Josue KOFFI'),
 ('2026-12-01', 'tevia', 'LAMOHA Uguette',           'Agent recouvrement', 'LAMOHA Uguette')
ON CONFLICT DO NOTHING;

INSERT INTO commissions.beneficiaires (mois, entite, nom, poste)
SELECT m.mois, 'tevia', p.nom, p.poste
FROM (VALUES (DATE '2026-11-01'), (DATE '2026-12-01')) m(mois)
CROSS JOIN (VALUES ('Assi Felix', 'Analyste crédit'), ('Jenifer Oka', 'Analyste crédit'),
                   ('Koffi Oura Ariel', 'Analyste crédit'), ('Yao Axelle', 'Analyste crédit'),
                   ('Directrice Crédit et Recouvrement', 'Directrice Crédit et Recouvrement'),
                   ('Coordinateur Crédit & Recouvrement', 'Coordinateur Crédit & Recouvrement'),
                   ('Chef d’équipe Crédit', 'Chef d’équipe Crédit'),
                   ('Customer Accounts & Complaints Officer', 'Customer Accounts & Complaints Officer')) p(nom, poste)
UNION ALL
SELECT m.mois, 'greeno', 'Directrice Crédit et Recouvrement', 'Directrice Crédit et Recouvrement'
FROM (VALUES (DATE '2026-11-01'), (DATE '2026-12-01')) m(mois)
ON CONFLICT DO NOTHING;

-- ---------------------------------------------------------------------------
-- 4. Novembre 2026 : objectifs et saisies validés le 18/12/2026
-- ---------------------------------------------------------------------------
-- Objectifs de novembre fixés par la directrice (absents de objectifs_agents).
-- team_performance ne lit que le mois en cours : ces lignes ne la changent pas.
INSERT INTO recouvrement.objectifs_agents (mois, entite, portefeuille, agent, objectif, source) VALUES
 ('2026-11-01', 'tevia', 'upya_tevia',  'TRAORÉ Gnagalé',           50000000, 'objectif de la directrice, novembre 2026'),
 ('2026-11-01', 'tevia', 'upya_tevia',  'COULIBALY Barakissa',      50000000, 'objectif de la directrice, novembre 2026'),
 ('2026-11-01', 'tevia', 'upya_tevia',  'KONAN Amoin Ella Armelle', 50000000, 'objectif de la directrice, novembre 2026'),
 ('2026-11-01', 'tevia', 'upya_tevia',  'KOUAMÉ Ama Kra Jessica',   50000000, 'objectif de la directrice, novembre 2026'),
 ('2026-11-01', 'tevia', 'surge_tevia', 'Danielle BLE',             30000000, 'objectif de la directrice, novembre 2026'),
 ('2026-11-01', 'tevia', 'surge_tevia', 'Josue KOFFI',              30000000, 'objectif de la directrice, novembre 2026')
ON CONFLICT (mois, entite, agent) DO NOTHING;

-- Encaissé par agent retenu pour novembre (collecte par agent de la directrice),
-- CDS2 KORA, réclamations ; GREENO : chiffres de l'équipe GREENO.
INSERT INTO commissions.saisies (mois, entite, cle, kpi, numerateur, denominateur, source) VALUES
 ('2026-11-01', 'tevia', 'TRAORÉ Gnagalé',           'cash_collection', 45040000, 50000000, 'collecte par agent de la directrice'),
 ('2026-11-01', 'tevia', 'COULIBALY Barakissa',      'cash_collection', 44940000, 50000000, 'collecte par agent de la directrice'),
 ('2026-11-01', 'tevia', 'KONAN Amoin Ella Armelle', 'cash_collection', 45930000, 50000000, 'collecte par agent de la directrice'),
 ('2026-11-01', 'tevia', 'KOUAMÉ Ama Kra Jessica',   'cash_collection', 44570000, 50000000, 'collecte par agent de la directrice'),
 ('2026-11-01', 'tevia', 'Danielle BLE',             'cash_collection', 30340000, 30000000, 'collecte par agent de la directrice'),
 ('2026-11-01', 'tevia', 'Josue KOFFI',              'cash_collection', 30960000, 30000000, 'collecte par agent de la directrice'),
 ('2026-11-01', 'tevia', 'upya_tevia',               'cash_collection', 180480000, 200000000, 'collecte par agent de la directrice'),
 ('2026-11-01', 'tevia', 'entite',                   'cash_collection', 241780000, 260000000, 'collecte par agent de la directrice'),
 ('2026-11-01', 'tevia', 'Assi Felix',               'cds2_7j', 244, 256, 'KORA, règles Lucien'),
 ('2026-11-01', 'tevia', 'Jenifer Oka',              'cds2_7j', 383, 390, 'KORA, règles Lucien'),
 ('2026-11-01', 'tevia', 'Koffi Oura Ariel',         'cds2_7j', 235, 236, 'KORA, règles Lucien'),
 ('2026-11-01', 'tevia', 'Yao Axelle',               'cds2_7j', 213, 213, 'KORA, règles Lucien'),
 ('2026-11-01', 'tevia', 'entite',                   'cds2_7j', 1175, 1220, 'KORA, règles Lucien'),
 ('2026-11-01', 'tevia', 'entite',                   'reclamations_5j', 1, 1, 'aucune réclamation en novembre : 100 %'),
 ('2026-11-01', 'greeno', 'entite', 'cds2_7j',         262, 269, 'fichier équipe GREENO'),
 ('2026-11-01', 'greeno', 'entite', 'a_jour_3m',       439, 459, 'fichier équipe GREENO, bloc superviseur'),
 ('2026-11-01', 'greeno', 'entite', 'fpd',             32995600, 943505827, 'fichier équipe GREENO, métriques au 30/11'),
 ('2026-11-01', 'greeno', 'entite', 'cash_collection', 47742776, 55000000, 'fichier équipe GREENO, bloc superviseur')
ON CONFLICT (mois, entite, cle, kpi) DO NOTHING;

-- ---------------------------------------------------------------------------
-- 5. Calcul des KPI par DELTA
-- ---------------------------------------------------------------------------

-- Portefeuilles des agents par mois : attribution figée ; novembre TEVIA,
-- non figé dans DELTA, repris de l'attribution courante de l'app.
CREATE OR REPLACE VIEW commissions.v_portefeuilles AS
SELECT a.mois, 'tevia'::text AS entite, a.nom_agent AS cle, a.numero_contrat
FROM recouvrement.attribution_tevia a
UNION ALL
SELECT DATE '2026-11-01', 'tevia', g.agent_credit, g.contract_number
FROM silver.greeno_client_contrat_tevia g
WHERE g.categorie IN ('upya_tevia', 'surge_tevia') AND g.agent_credit IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM recouvrement.attribution_tevia x WHERE x.mois = DATE '2026-11-01')
UNION ALL
SELECT a.mois, 'greeno', a.code_agent, a.numero_contrat
FROM recouvrement.attribution_greeno a
WHERE a.code_agent IS NOT NULL;

-- Objectifs par périmètre : agent, catégorie, entité
CREATE OR REPLACE VIEW commissions.v_objectifs AS
SELECT mois, entite, agent AS cle, objectif FROM recouvrement.objectifs_agents
UNION ALL
SELECT mois, entite, portefeuille, sum(objectif) FROM recouvrement.objectifs_agents GROUP BY 1, 2, 3
UNION ALL
SELECT mois, entite, 'entite', sum(objectif) FROM recouvrement.objectifs_agents GROUP BY 1, 2;

-- Résultats DELTA : une ligne par mois, entité, périmètre (cle) et KPI
CREATE TABLE IF NOT EXISTS commissions.kpi_delta (
    mois         date NOT NULL,
    entite       text NOT NULL,
    cle          text NOT NULL,
    kpi          text NOT NULL,
    numerateur   numeric,
    denominateur numeric,
    arrete       date NOT NULL,
    calcule_le   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (mois, entite, cle, kpi)
);

-- Calcule un mois (par défaut le mois en cours, arrêté à la dernière photo).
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

    SELECT count(*) INTO n FROM commissions.kpi_delta WHERE mois = v_mois;
    RETURN n;
END
$f$;

-- À lancer chaque jour : mois en cours, et mois précédent jusqu'au 5 du mois.
CREATE OR REPLACE FUNCTION commissions.calculer_auto()
RETURNS text
LANGUAGE plpgsql AS $f$
DECLARE r text;
BEGIN
    r := 'mois en cours : ' || commissions.calculer(CURRENT_DATE) || ' lignes';
    IF extract(day FROM CURRENT_DATE) <= 5 THEN
        r := r || ' ; mois précédent : ' || commissions.calculer((CURRENT_DATE - interval '1 month')::date) || ' lignes';
    END IF;
    RETURN r;
END
$f$;

-- KPI retenus : la saisie remplace le calcul DELTA du même KPI
CREATE OR REPLACE VIEW commissions.v_kpi AS
SELECT COALESCE(s.mois, d.mois) AS mois, COALESCE(s.entite, d.entite) AS entite,
       COALESCE(s.cle, d.cle) AS cle, COALESCE(s.kpi, d.kpi) AS kpi,
       COALESCE(s.numerateur, d.numerateur) AS numerateur,
       COALESCE(s.denominateur, d.denominateur) AS denominateur,
       CASE WHEN COALESCE(s.denominateur, d.denominateur) > 0
            THEN COALESCE(s.numerateur, d.numerateur) / COALESCE(s.denominateur, d.denominateur) END AS valeur,
       d.numerateur AS numerateur_delta, d.denominateur AS denominateur_delta,
       CASE WHEN s.cle IS NOT NULL THEN 'saisie : ' || s.source ELSE 'DELTA' END AS source
FROM commissions.kpi_delta d
FULL JOIN commissions.saisies s
  ON s.mois = d.mois AND s.entite = d.entite AND s.cle = d.cle AND s.kpi = d.kpi;

-- Calcul ligne à ligne
CREATE OR REPLACE VIEW commissions.v_calcul AS
WITH l AS (
    SELECT b.mois, b.entite, b.nom, b.poste, r.ordre, r.kpi, r.libelle, r.montant, r.sens, r.seuil,
           CASE r.perimetre WHEN 'portefeuille' THEN b.portefeuille
                            WHEN 'personne' THEN b.nom
                            ELSE r.perimetre END AS cle
    FROM commissions.beneficiaires b
    JOIN commissions.bareme r ON r.entite = b.entite AND r.poste = b.poste
),
v AS (
    SELECT l.*, k.numerateur, k.denominateur, k.valeur, k.source,
           CASE WHEN k.valeur IS NULL THEN 'Sans objet'
                WHEN l.seuil IS NULL THEN 'Cible non fixée'
                WHEN l.sens = '≥' AND k.valeur >= l.seuil THEN 'Oui'
                WHEN l.sens = '≤' AND k.valeur <= l.seuil THEN 'Oui'
                ELSE 'Non' END AS atteint
    FROM l
    LEFT JOIN commissions.v_kpi k ON k.mois = l.mois AND k.entite = l.entite AND k.cle = l.cle AND k.kpi = l.kpi
)
SELECT mois, entite, nom, poste, ordre, kpi, libelle, cle AS perimetre, montant, sens, seuil,
       numerateur, denominateur, round(valeur, 4) AS resultat, atteint,
       CASE WHEN atteint <> 'Oui' THEN 0
            WHEN sens = '≥' THEN round(LEAST(valeur, 1), 4)
            ELSE 1 END AS prorata,
       CASE WHEN atteint <> 'Oui' THEN 0
            WHEN sens = '≥' THEN round(montant * LEAST(valeur, 1))
            ELSE montant END AS commission,
       source
FROM v;

-- Récapitulatif par bénéficiaire
CREATE OR REPLACE VIEW commissions.v_recap AS
SELECT mois, entite, nom, poste,
       sum(montant) AS variable_cible,
       sum(commission) AS commission,
       round(sum(commission) / NULLIF(sum(montant), 0), 4) AS taux_atteinte
FROM commissions.v_calcul
GROUP BY 1, 2, 3, 4;

-- Lecture pour Metabase et les comptes de l'app
DO $do$
DECLARE r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['role_read', 'lucien'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('GRANT USAGE ON SCHEMA commissions TO %I', r);
            EXECUTE format('GRANT SELECT ON ALL TABLES IN SCHEMA commissions TO %I', r);
        END IF;
    END LOOP;
END
$do$;

COMMIT;

-- Premier calcul : novembre (clos) et décembre (à date)
SELECT commissions.calculer(DATE '2026-11-01');
SELECT commissions.calculer(DATE '2026-12-01');

-- ---------------------------------------------------------------------------
-- Contrôles
-- ---------------------------------------------------------------------------
-- a. Novembre : 102 955 pour la directrice TEVIA, 504 253 pour l'équipe TEVIA
--    (fichiers du 18/12), 92 955 pour la directrice GREENO si le PAR 30 GREENO passe
SELECT entite, poste = 'Directrice Crédit et Recouvrement' AS directrice, sum(commission)
FROM commissions.v_recap WHERE mois = DATE '2026-11-01' GROUP BY 1, 2 ORDER BY 1, 2;

-- b. Détail de novembre
SELECT * FROM commissions.v_calcul WHERE mois = DATE '2026-11-01' ORDER BY entite, poste, nom, ordre;

-- c. Décembre à date (résultat provisoire jusqu'au 31/12)
SELECT * FROM commissions.v_recap WHERE mois = DATE '2026-12-01' ORDER BY entite, poste, nom;
