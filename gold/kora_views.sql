-- ============================================================================
-- gold/kora_views.sql  (21/12/2026, v1)
-- KORA (CRM interne, base harmdb) : vues Gold sur les tables copiées dans
-- Silver par bronze/kora/kora_tables_loader.py.
-- À exécuter dans pgAdmin, sur DELTA, APRÈS le premier chargement des tables
-- silver.kora_* (les vues en ont besoin pour être créées).
--
-- gold.kora_contrats : une ligne par contrat KORA, avec
--   * le vendeur, sa fonction et son N+1 ;
--   * le dernier credit scoring visible du client (règle de Lucien) ;
--   * le deposit UPYA (statut, premier paiement, paiement complet) ;
--   * le CDS2 selon les règles convenues avec Lucien le 17/12/2026 :
--     décision = 1 (Validé), date de validation renseignée, deposit complet,
--     scoring fait par un autre analyste que Kabore Ambizeta ;
--   * le délai validation − deposit, et le CDS2 sous 7 jours (une validation
--     faite avant le deposit compte).
-- Entité : client.entite_id_client = 2 → TEVIA (les autres codes sont
-- affichés tels quels en attendant leur libellé).
-- ============================================================================

SET lock_timeout = '60s';
BEGIN;

CREATE OR REPLACE VIEW gold.kora_contrats AS
WITH cs AS (   -- dernier scoring visible de chaque client
    SELECT DISTINCT ON (s.id_client)
           s.id_client,
           NULLIF(s.q42_cs::text, '')                    AS decision_credit,
           NULLIF(s.q43_cs::text, '')::date              AS date_validation,
           s.date_cs::date                               AS date_scoring,
           s.id_agent                                    AS id_analyste
    FROM silver.kora_credit_scoring s
    WHERE COALESCE(NULLIF(s.visibilite_cs::text, '')::int, 1) = 1
    ORDER BY s.id_client, s.date_cs DESC NULLS LAST, s.heure_cs DESC NULLS LAST, s.created_at DESC
),
dep AS (
    SELECT DISTINCT ON (d.num_contrat_upya)
           d.num_contrat_upya,
           d.statut                                      AS statut_deposit,
           NULLIF(d.premier_paiement_le::text, '')::timestamp AS premier_paiement_le,
           NULLIF(d.complet_le::text, '')::timestamp     AS complet_le
    FROM silver.kora_upya_deposits d
    ORDER BY d.num_contrat_upya, d.complet_le DESC NULLS LAST
),
base AS (
    SELECT c.num_contrat_upya,
           c.num_contrat,
           c.date_contrat::date                          AS date_contrat,
           c.statut::text                                AS statut_contrat,
           cl.entite_id_client                           AS code_entite,
           CASE cl.entite_id_client::text WHEN '2' THEN 'tevia'
                ELSE 'entite ' || cl.entite_id_client::text END AS entite,
           c.id_client,
           c.id_agent,
           TRIM(COALESCE(a.nom_agent, '') || ' ' || COALESCE(a.prenoms_agent, ''))   AS vendeur,
           f.lib_fonction                                AS fonction_vendeur,
           TRIM(COALESCE(n1.nom_agent, '') || ' ' || COALESCE(n1.prenoms_agent, '')) AS n1_vendeur,
           p.lib_prod                                    AS kit,
           cs.decision_credit,
           CASE cs.decision_credit WHEN '1' THEN 'Validé' WHEN '2' THEN 'Invalidé'
                WHEN '3' THEN 'Appel non répondu' WHEN '4' THEN 'En cours de traitement'
                WHEN '5' THEN 'En attente de mise à jour' WHEN '6' THEN 'En cours'
                WHEN '7' THEN 'En cours de traitement' WHEN '8' THEN 'Injoignable'
                ELSE 'Code ' || cs.decision_credit END AS libelle_decision,
           cs.date_validation,
           cs.date_scoring,
           TRIM(COALESCE(an.nom_agent, '') || ' ' || COALESCE(an.prenoms_agent, '')) AS analyste,
           dep.statut_deposit,
           dep.premier_paiement_le,
           dep.complet_le,
           c.created_at::timestamp                       AS cree_le
    FROM silver.kora_contrat c
    JOIN silver.kora_client cl ON cl.id_client = c.id_client
    LEFT JOIN silver.kora_agent a     ON a.id_agent = c.id_agent
    LEFT JOIN silver.kora_fonction f  ON f.id_fonction = a.id_fonction
    LEFT JOIN silver.kora_agent n1    ON n1.id_agent = a.sup_agent_id
    LEFT JOIN silver.kora_produit p   ON p.id_prod = c.id_prod
    LEFT JOIN cs                      ON cs.id_client = c.id_client
    LEFT JOIN silver.kora_agent an    ON an.id_agent = cs.id_analyste
    LEFT JOIN dep                     ON dep.num_contrat_upya = c.num_contrat_upya
)
SELECT b.*,
       (b.statut_deposit = 'full_deposit' AND b.complet_le IS NOT NULL) AS deposit_complet,
       b.complet_le::date                                             AS date_deposit_complet,
       (b.analyste ILIKE '%Kabore Ambizeta%')                         AS scoring_kabore,
       (b.decision_credit = '1' AND b.date_validation IS NOT NULL
        AND b.statut_deposit = 'full_deposit' AND b.complet_le IS NOT NULL
        AND b.analyste NOT ILIKE '%Kabore Ambizeta%')                 AS cds2,
       CASE WHEN b.date_validation IS NOT NULL AND b.complet_le IS NOT NULL
            THEN b.date_validation - b.complet_le::date END           AS delai_validation_jours,
       (b.decision_credit = '1' AND b.date_validation IS NOT NULL
        AND b.statut_deposit = 'full_deposit' AND b.complet_le IS NOT NULL
        AND b.analyste NOT ILIKE '%Kabore Ambizeta%'
        AND b.date_validation - b.complet_le::date <= 7)              AS cds2_sous_7j
FROM base b;

COMMENT ON VIEW gold.kora_contrats IS
  'KORA (harmdb) : un contrat par ligne, vendeur, dernier scoring, deposit et CDS2 (règles Lucien, 17/12/2026)';

-- CDS2 par mois de deposit complet et par analyste (TEVIA)
CREATE OR REPLACE VIEW gold.kora_cds2_mensuel AS
SELECT date_trunc('month', date_deposit_complet)::date AS mois,
       entite,
       analyste,
       count(*) FILTER (WHERE deposit_complet)         AS deposits_complets,
       count(*) FILTER (WHERE cds2)                    AS cds2_valides,
       count(*) FILTER (WHERE cds2_sous_7j)            AS cds2_sous_7j,
       round(count(*) FILTER (WHERE cds2_sous_7j)::numeric
             / NULLIF(count(*) FILTER (WHERE cds2), 0), 4) AS taux_cds2_sous_7j
FROM gold.kora_contrats
WHERE deposit_complet
GROUP BY GROUPING SETS ((1, 2, 3), (1, 2));

COMMENT ON VIEW gold.kora_cds2_mensuel IS
  'CDS2 KORA par mois de deposit complet ; analyste vide = total de l''entité';

DO $do$
DECLARE r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['role_read', 'lucien'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('GRANT SELECT ON gold.kora_contrats, gold.kora_cds2_mensuel TO %I', r);
        END IF;
    END LOOP;
END
$do$;

COMMIT;

-- Contrôles
-- a. Volumes : contrats par entité et par mois de contrat
SELECT entite, date_trunc('month', date_contrat)::date AS mois, count(*)
FROM gold.kora_contrats GROUP BY 1, 2 ORDER BY 1, 2;
-- b. Décembre TEVIA : doit retrouver le rapport du DC (1-20/12 : 603 deposits
--    complets, 538 CDS2, 536 sous 7 jours)
SELECT * FROM gold.kora_cds2_mensuel
WHERE mois = DATE '2026-12-01' AND entite = 'tevia' ORDER BY analyste NULLS FIRST;
