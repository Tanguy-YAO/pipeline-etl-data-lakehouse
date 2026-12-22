-- ============================================================================
-- surge_service_tasks_views.sql  (21/12/2026, v1)
-- Tri des service tasks ZOLA chargées sans filtre par
-- silver/surge/service_tasks_loader.py.
--
-- Principe : silver garde tout, y compris les actions de recouvrement.
-- C'est ici qu'on choisit ce qui compte comme panne.
--
-- Trois objets :
--   1. gold.surge_action_familles   référentiel action → famille, modifiable
--                                   sans toucher aux vues
--   2. gold.v_surge_service_tasks   l'export enrichi (famille, ouvert)
--   3. gold.v_sav_ouvert            une ligne par installation ayant une
--                                   panne technique en attente
--
-- Familles (lecture du TCD de la feuille SURGE_SERVICE TASKS, 21/12/2026) :
--   Recouvrement        les onze actions en rouge, exclues du marqueur SAV
--   Panne technique     ce que l'AAJ et NEoT appellent une panne
--   Réclamation         litiges agent et audits de contrat
--   Mouvement de parc   retraits, désinstallations, déménagements
--   Vente d'appareil    achats d'appareils
--
-- Exécution : tout le fichier d'un bloc, un seul onglet pgAdmin.
-- Relançable sans perte : le référentiel est rempli en ON CONFLICT DO NOTHING,
-- donc une reclassification faite à la main n'est jamais écrasée.
-- ============================================================================

SET lock_timeout = '60s';


-- ----------------------------------------------------------------------------
-- 1. Référentiel des familles d'action
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS gold.surge_action_familles (
    action      TEXT PRIMARY KEY,
    famille     TEXT NOT NULL,
    commentaire TEXT
);

COMMENT ON TABLE gold.surge_action_familles IS
    'Classement des actions ZOLA. Pour reclasser une action, faire un UPDATE ici : les vues suivent.';

INSERT INTO gold.surge_action_familles (action, famille, commentaire) VALUES
    ('Light Rider Troubleshoot',            'Panne technique',   NULL),
    ('Light Rider Appliance Troubleshoot',  'Panne technique',   NULL),
    ('Replace defective meter box',         'Panne technique',   NULL),
    ('Replace defective appliance',         'Panne technique',   NULL),
    ('Missing appliance',                   'Panne technique',   NULL),
    ('Missing TV remote',                   'Panne technique',   NULL),
    ('Retail pickup missing appliance',     'Panne technique',   NULL),
    ('Follow up on service task',           'Panne technique',   'Relance d''une panne déjà ouverte'),

    ('Contract Audit',                      'Réclamation',       NULL),
    ('Agent kept money',                    'Réclamation',       NULL),
    ('Complaint about agent',               'Réclamation',       NULL),
    ('Overcharged by agent',                'Réclamation',       NULL),
    ('Audit Installation',                  'Réclamation',       NULL),
    ('Follow up on installation task',      'Réclamation',       NULL),

    ('Request for removal of system',       'Mouvement de parc', 'Alimente les candidats au retrait (KPI-11)'),
    ('Uninstall customer system',           'Mouvement de parc', NULL),
    ('Remove system',                       'Mouvement de parc', NULL),
    ('Move customer system to new location','Mouvement de parc', NULL),

    ('Appliance purchase',                  'Vente d''appareil', NULL),
    ('Appliance Purchase - Remote',         'Vente d''appareil', NULL),
    ('Retail appliance purchase',           'Vente d''appareil', NULL),
    ('Add Appliance DURING INSTALLATION',   'Vente d''appareil', NULL),

    ('Field Collection',                                 'Recouvrement', 'Rouge au TCD'),
    ('Harvest Collection',                               'Recouvrement', 'Rouge au TCD'),
    ('Non-paying customer: Win back non-paying customer','Recouvrement', 'Rouge au TCD'),
    ('Winback Call 2',                                   'Recouvrement', 'Rouge au TCD'),
    ('Winback Call 3',                                   'Recouvrement', 'Rouge au TCD'),
    ('Payment follow up task',                           'Recouvrement', 'Rouge au TCD'),
    ('Contract Novation Outbound Call',                  'Recouvrement', 'Rouge au TCD'),
    ('Customer did not receive contract',                'Recouvrement', 'Rouge au TCD'),
    ('Feet on the Street',                               'Recouvrement', 'Rouge au TCD'),
    ('Review Installation Audit',                        'Recouvrement', 'Rouge au TCD'),
    ('Upgrade to new service level',                     'Recouvrement', 'Rouge au TCD')
ON CONFLICT (action) DO NOTHING;


-- ----------------------------------------------------------------------------
-- 2. L'export enrichi
--    ouvert : la tâche n'est ni terminée, ni annulée, ni en échec.
--
--    Statuts observés après chargement du 21/12/2026 : Canceled, Completed,
--    Open, Assigned, Pending, Failed. 'Pending' n'apparaissait pas dans le
--    TCD de la feuille ; 1 414 lignes, aucune avec date de clôture, donc
--    comptée comme ouverte. Presque uniquement des achats d'appareil.
--    Si un nouveau statut apparaît un jour, le contrôle 6 en bas le signale.
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW gold.v_surge_service_tasks AS
SELECT t.id,
       t.installation_id,
       'N' || t.installation_id                      AS numero_contrat,
       t.customer_id,
       t.customer_name,
       t.region,
       t.district,
       t.ward                                        AS localite,
       t.financial_type                              AS produit,
       t.action,
       COALESCE(f.famille, 'Non classée')            AS famille,
       t.status                                      AS statut,
       (t.status IN ('Open', 'Assigned', 'Pending'))            AS ouvert,
       t.assignee,
       t.notes,
       t.requested                                   AS date_demande,
       t.assigned                                    AS date_assignation,
       t.completed                                   AS date_cloture,
       CASE WHEN t.status IN ('Open', 'Assigned', 'Pending') AND t.requested IS NOT NULL
            THEN (CURRENT_DATE - t.requested)
       END                                           AS anciennete_jours,
       CASE WHEN t.completed IS NOT NULL AND t.requested IS NOT NULL
            THEN (t.completed - t.requested)
       END                                           AS delai_traitement_jours,
       t.charge_le
FROM silver.surge_service_tasks t
LEFT JOIN gold.surge_action_familles f ON f.action = t.action;

COMMENT ON VIEW gold.v_surge_service_tasks IS
    'Service tasks ZOLA avec famille d''action, ancienneté et délai de traitement. numero_contrat = N || installation_id.';


-- ----------------------------------------------------------------------------
-- 3. Pannes techniques en attente, une ligne par installation
--    On retient la plus ancienne : c'est elle qui qualifie le client.
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW gold.v_sav_ouvert AS
WITH pannes AS (
    SELECT *
    FROM gold.v_surge_service_tasks
    WHERE famille = 'Panne technique'
      AND ouvert
      AND installation_id IS NOT NULL
),
plus_ancienne AS (
    SELECT DISTINCT ON (installation_id)
           installation_id, numero_contrat, action, statut,
           date_demande, anciennete_jours, assignee, notes
    FROM pannes
    ORDER BY installation_id, date_demande NULLS LAST
)
SELECT p.installation_id,
       p.numero_contrat,
       TRUE                                  AS ticket_sav_ouvert,
       p.action                              AS action_sav,
       p.statut                              AS statut_sav,
       p.date_demande                        AS date_demande_sav,
       p.anciennete_jours                    AS anciennete_sav_jours,
       p.assignee                            AS technicien_sav,
       p.notes                               AS notes_sav,
       n.nb                                  AS nb_pannes_ouvertes
FROM plus_ancienne p
JOIN (SELECT installation_id, COUNT(*) AS nb
      FROM pannes GROUP BY installation_id) n
  ON n.installation_id = p.installation_id;

COMMENT ON VIEW gold.v_sav_ouvert IS
    'Une ligne par installation ayant au moins une panne technique non close. Panne la plus ancienne retenue. Source du marqueur SAV du fichier quotidien NEoTCI.';


-- ----------------------------------------------------------------------------
-- 4. Pannes à reporter dans UPYA
--
--    Les pannes ont cessé d'être créées dans SURGE courant 2025, ce qui a
--    motivé la migration. Les tâches techniques encore ouvertes doivent
--    donc être ressaisies dans UPYA sous le contrat migré correspondant.
--
--    Le pont est numero_origine = installation_id : les 702 pannes ouvertes
--    se rattachent toutes à un contrat UPYA (21/12/2026).
--
--    anciennete_jours est volontairement exposée : une panne de 2017 ne se
--    reporte pas comme une panne de 2026. Le tri appartient aux opérations.
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW gold.v_pannes_a_reporter_upya AS
SELECT u.contract_number        AS contrat_upya,
       u.entite,
       t.installation_id        AS numero_origine,
       u.customer_name          AS client,
       u.phone_number           AS telephone,
       u.phone_number_2         AS telephone_2,
       u.region,
       u.sub_prefecture         AS sous_prefecture,
       u.village,
       u.product_name           AS produit,
       u.contract_status        AS statut_contrat,
       t.action                 AS type_panne,
       t.statut                 AS statut_tache,
       t.date_demande,
       t.anciennete_jours,
       t.assignee               AS technicien_zola,
       t.notes,
       t.id                     AS id_tache_zola
FROM gold.v_surge_service_tasks t
JOIN gold.unified_contracts u ON u.numero_origine = t.installation_id
WHERE t.famille = 'Panne technique'
  AND t.ouvert
ORDER BY u.entite, t.date_demande;

COMMENT ON VIEW gold.v_pannes_a_reporter_upya IS
    'Pannes techniques restées ouvertes dans SURGE, rattachées à leur contrat UPYA migré, à ressaisir dans UPYA. id_tache_zola conserve le lien avec la tâche d''origine.';


-- ----------------------------------------------------------------------------
-- 5. Marqueur SAV unifié, par contrat
--
--    Deux sources, réunies dès maintenant pour que la bascule se fasse
--    toute seule :
--      SURGE  les pannes techniques restées ouvertes, qui ne sont plus
--             alimentées depuis le printemps 2026
--      UPYA   les tickets actifs, qui prendront le relais à mesure que les
--             pannes y seront ressaisies pour les contrats migrés
--
--    La déclaration la plus récente qualifie le contrat. date_declaration
--    et anciennete_jours accompagnent toujours le marqueur : une panne
--    déclarée il y a trois ans ne se lit pas comme une panne de la semaine.
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW gold.v_sav_contrat AS
WITH depuis_surge AS (
    SELECT numero_contrat,
           'SURGE'::text  AS source_sav,
           action         AS type_panne,
           statut         AS statut_panne,
           date_demande   AS date_declaration
    FROM gold.v_surge_service_tasks
    WHERE famille = 'Panne technique'
      AND ouvert
      AND installation_id IS NOT NULL
),
depuis_upya AS (
    SELECT t.contract_number                          AS numero_contrat,
           'UPYA'::text                               AS source_sav,
           COALESCE(NULLIF(TRIM(t.title), ''), 'Ticket UPYA') AS type_panne,
           t.progress                                 AS statut_panne,
           t.created_at_src::date                     AS date_declaration
    FROM silver.upya_tickets t
    WHERE t.status = 'Active'
      AND t.progress IS DISTINCT FROM 'Rejected'
      AND t.closed_on IS NULL
      AND t.contract_number IS NOT NULL
),
toutes AS (
    SELECT * FROM depuis_surge
    UNION ALL
    SELECT * FROM depuis_upya
),
plus_recente AS (
    SELECT DISTINCT ON (numero_contrat) *
    FROM toutes
    ORDER BY numero_contrat, date_declaration DESC NULLS LAST
)
SELECT p.numero_contrat,
       TRUE                                      AS panne_non_resolue,
       p.type_panne,
       p.statut_panne,
       p.source_sav,
       p.date_declaration,
       CURRENT_DATE - p.date_declaration         AS anciennete_jours,
       n.nb                                      AS nb_pannes_non_resolues
FROM plus_recente p
JOIN (SELECT numero_contrat, COUNT(*) AS nb FROM toutes GROUP BY 1) n
  ON n.numero_contrat = p.numero_contrat;

COMMENT ON VIEW gold.v_sav_contrat IS
    'Marqueur SAV par contrat : panne déclarée et non close, venant de SURGE (historique figé) ou d''UPYA (tickets actifs). Déclaration la plus récente retenue. Toujours lire avec date_declaration et anciennete_jours.';


-- ============================================================================
-- CONTRÔLES
-- ============================================================================

-- 1. Actions non classées : doit être vide. Toute nouvelle action de l'export
--    apparaît ici et doit être ajoutée au référentiel.
SELECT action, COUNT(*) AS taches
FROM gold.v_surge_service_tasks
WHERE famille = 'Non classée'
GROUP BY 1
ORDER BY 2 DESC;

-- 2. Répartition par famille et statut. Ordre de grandeur attendu au
--    21/12/2026, parc CIV entier, d'après le TCD de la feuille source :
--    environ 700 tâches ouvertes en panne technique, 3 800 en réclamation,
--    670 en mouvement de parc, 1 500 en vente d'appareil (dont les 1 409
--    'Pending'). Les chiffres définitifs sortent d'ici.
SELECT famille,
       COUNT(*)                        AS taches,
       COUNT(*) FILTER (WHERE ouvert)  AS ouvertes
FROM gold.v_surge_service_tasks
GROUP BY 1
ORDER BY 3 DESC;

-- 6. Statuts présents dans l'export. Tout statut absent de la liste connue
--    (Open, Assigned, Pending, Completed, Canceled, Failed) doit être
--    arbitré : ouvert ou clos ? La vue le compte comme clos par défaut.
SELECT status,
       COUNT(*)                                 AS taches,
       COUNT(completed)                         AS avec_date_cloture,
       MIN(requested)                           AS plus_ancienne,
       MAX(requested)                           AS plus_recente
FROM silver.surge_service_tasks
GROUP BY 1
ORDER BY 2 DESC;

-- 3. Rattachement au portefeuille NEoTCI.
SELECT COUNT(*)                                            AS contrats_neotci,
       COUNT(*) FILTER (WHERE s.ticket_sav_ouvert)         AS avec_panne_ouverte,
       ROUND(AVG(s.anciennete_sav_jours) FILTER (WHERE s.ticket_sav_ouvert), 1)
                                                           AS anciennete_moyenne_jours
FROM recouvrement.contrats_neotci c
LEFT JOIN gold.v_sav_ouvert s ON s.numero_contrat = c.numero_contrat;

-- 4. Délai de dépannage des pannes closes, par mois de demande.
SELECT date_trunc('month', date_demande)::date       AS mois,
       COUNT(*)                                      AS pannes_closes,
       ROUND(AVG(delai_traitement_jours), 1)         AS delai_moyen_jours,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY delai_traitement_jours)
                                                     AS delai_median_jours
FROM gold.v_surge_service_tasks
WHERE famille = 'Panne technique'
  AND date_cloture IS NOT NULL
  AND date_demande >= DATE '2026-01-01'
GROUP BY 1
ORDER BY 1;

-- 5. Candidats au retrait (KPI-11) : demandes de retrait encore ouvertes.
SELECT numero_contrat, action, statut, date_demande, anciennete_jours
FROM gold.v_surge_service_tasks
WHERE famille = 'Mouvement de parc'
  AND action = 'Request for removal of system'
  AND ouvert
ORDER BY date_demande;
