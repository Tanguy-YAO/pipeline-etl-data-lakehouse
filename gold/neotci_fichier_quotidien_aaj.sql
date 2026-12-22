-- ============================================================================
-- neotci_fichier_quotidien_aaj.sql  (22/12/2026, v4)
--
-- Fichier quotidien des clients NEoTCI en retard, à envoyer à l'agent
-- d'affaires judiciaires (AAJ). Obligation contractuelle, articles 2.3 et
-- 4.1 du contrat ZECI / AAJ : liste transmise par mail, tous les jours.
--
-- DÉFINITION DU RETARD
--   Un client est en retard dès le premier jour de blocage, ce qui
--   correspond au CLD de TEVIA. Dans DELTA : jours_retard >= 1, soit
--   prochaine_echeance < CURRENT_DATE. Aucune tranche n'est exclue :
--   le contrat ne plafonne pas le retard, donc le stock 180 jours et plus
--   figure dans la liste, repéré par bucket_par pour permettre le suivi
--   séparé demandé par NEoT (KPI-12).
--   Volume au 21/12/2026 : 11 977 lignes, dont 10 394 à 180 jours et plus.
--
-- ORDRE DES COLONNES
--   Groupées par usage : qui, où le joindre, quel système, quel retard,
--   quels montants, quels paiements, quel SAV, puis le suivi interne.
--   Les sept champs de l'article 4.1 restent tous présents, répartis dans
--   ces groupes : numero_compte, numero_compteur, nom_client, type_systeme,
--   montant_creance, montant_impayes, montant_restant_du.
--
-- LES TROIS MONTANTS DE DETTE, À NE PAS CONFONDRE
--   montant_impayes_echu  ce qui aurait dû être payé à ce jour et ne l'a
--                         pas été. C'est la créance exigible, la seule
--                         que l'AAJ peut réclamer aujourd'hui.
--   montant_non_echu      les échéances futures, pas encore exigibles.
--   solde_total_contrat   la somme des deux, tout ce qui reste sur le
--                         contrat.
--   Les intitulés de l'article 4.1 sont « montant des impayés » et
--   « montant restant dû ». Le contrat impose les informations, pas leurs
--   libellés : montant_impayes_echu et solde_total_contrat portent
--   exactement ces deux informations, sous un nom qui se lit sans
--   explication. montant_non_echu est un ajout, il rend la soustraction
--   visible.
--   Les deux se rejoignent quand l'échéancier est arrivé à son terme :
--   plus aucune échéance n'est à venir, donc tout le solde est exigible.
--   Au 22/12/2026, c'est le cas de 10 740 lignes sur 11 966, et dans
--   toutes la fin théorique de l'échéancier est dépassée. Les 1 226 autres
--   sont des clients encore dans leur calendrier, écart moyen 32 695 F.
--   Une seule ligne sort de la règle (N716698) : la source SURGE y donne
--   un restant dû nul alors que le total payé reste sous la créance.
--
-- CHAMPS
--   Les champs viennent de l'article 4.1, de l'Annexe 2 et des ajouts
--   demandés par NEoT.
--   product_series suit la règle TEVIA : tout produit contenant "Flex"
--   est Z-SERIES, les trois plus anciens (Primo, Plus, Class) sont
--   M-SERIES. Couverture vérifiée : 100 % du portefeuille.
--   La localité vient de gold.unified_contracts (sous-préfecture), seule
--   source renseignée sur les 13 700 contrats. Le village est vide partout
--   côté SURGE, il n'est donc pas repris.
--
--   Le marqueur SAV vient de gold.v_sav_contrat, qui réunit deux sources :
--   les pannes SURGE restées ouvertes, figées depuis le printemps 2026, et
--   les tickets UPYA actifs, qui prendront le relais dès que les pannes y
--   seront ressaisies pour les contrats migrés. Aucune intervention ne sera
--   nécessaire ici au moment de la bascule.
--
--   La colonne s'appelle panne_non_resolue, et non "panne en attente", et
--   elle est toujours accompagnée de sa date et de son ancienneté. Au
--   21/12/2026, 281 clients de la liste portent une panne déclarée jamais
--   close, dont 259 dans la tranche 180 jours et plus, certaines déclarées
--   il y a plus de six ans. Sans la date à côté, le marqueur mentirait.
--
-- HISTORIQUE DES PAIEMENTS
--   recouvrement.contrats_neotci ne connaît que les paiements passés par
--   UPYA, c'est-à-dire depuis la migration du 31 octobre 2026. Utilisée
--   telle quelle, la date du dernier paiement était vide pour 11 495
--   clients sur 11 966, qui avaient pourtant tous payé. Un fichier qui
--   annonce « aucun paiement » à un huissier pour un client ayant versé
--   des centaines de milliers de francs n'est pas utilisable.
--
--   Les trois colonnes de paiement sont donc recalculées ici sur deux
--   sources recollées au 31 octobre 2026 : silver.surge_payments avant
--   cette date, gold.unified_transactions à partir d'elle. La coupure est
--   franche pour ne rien compter deux fois ; les paiements SURGE du
--   31 octobre lui-même, dix-sept au total, sont laissés de côté.
--   Résultat : 11 419 clients sur 11 966 ont une date, la plus ancienne
--   remontant à 2017, et 35 paiements en moyenne par client.
--
--   Côté SURGE, seuls les paiements au statut « Processed » et de type
--   « Mobile Payment » ou « Petty Cash » sont comptés : les remboursements,
--   remises et gestes commerciaux ne sont pas des paiements du client.
--
--   Cette reconstitution coûte une dizaine de secondes à l'exécution, le
--   temps de parcourir les 3,2 millions de paiements SURGE. Acceptable
--   pour un fichier tiré une fois par jour.
--
-- FRAÎCHEUR
--   date_photo est l'horodatage réel du rafraîchissement des contrats,
--   pas la date du jour. Si le pipeline échoue une nuit, l'AAJ et nous
--   voyons immédiatement que le fichier porte la photo de la veille.
--
-- MISE EN PLACE DANS METABASE
--   1. Question SQL : SELECT * FROM recouvrement.neotci_fichier_quotidien
--      Nom : "AAJ - Clients en retard du jour"
--   2. Tableau de bord dédié ne contenant que cette question.
--   3. Abonnement : tous les jours à 7 h 30 UTC. Le pipeline tourne à 6 h,
--      ce qui laisse de la marge. Format xlsx, option "envoyer seulement
--      les pièces jointes" pour que l'AAJ reçoive un fichier propre.
--      Les pièces jointes Metabase montent à 1 048 575 lignes, nos 12 000
--      passent sans réglage particulier.
--   4. Destinataires : l'AAJ, plus une adresse interne en copie
--      systématique. Vu le différend sur le taux de performance, pouvoir
--      prouver l'envoi quotidien a de la valeur.
--   5. Second abonnement, interne seulement, sur la question de contrôle
--      ci-dessous : il tient en une ligne et signale un fichier vide ou périmé.
--
-- DONNÉES PERSONNELLES
--   Ce fichier sort des noms et des numéros de téléphone vers un cabinet
--   externe. C'est prévu à l'article 2.3 et couvert par la clause de
--   confidentialité 9.10. La liste des destinataires doit rester courte
--   et tracée.
--
-- Exécution : dans pgAdmin, lecture seule sur les sources.
-- ============================================================================

SET lock_timeout = '60s';


-- ----------------------------------------------------------------------------
-- 0. Suppression préalable
--
--    CREATE OR REPLACE VIEW n'accepte d'ajouter des colonnes qu'à la fin de
--    la liste. Les colonnes SAV s'insérant avant celles de l'agent, il faut
--    supprimer puis recréer. La vue de contrôle en dépend, donc elle tombe
--    aussi ; elle est recréée en section 2, quelques lignes plus bas.
--
--    PRÉREQUIS : gold.v_sav_contrat doit exister. Elle est créée par la
--    section 5 de gold/surge_service_tasks_views.sql. Exécuter ce
--    fichier-là en premier.
-- ----------------------------------------------------------------------------

DROP VIEW IF EXISTS recouvrement.v_neotci_fichier_controle;
DROP VIEW IF EXISTS recouvrement.neotci_fichier_quotidien;


-- ----------------------------------------------------------------------------
-- 1. Le fichier quotidien
-- ----------------------------------------------------------------------------

CREATE VIEW recouvrement.neotci_fichier_quotidien AS
WITH paiements_surge AS (
    -- Historique d'avant la migration, par numéro de compteur
    SELECT p.account                AS numero_compteur,
           MAX(p.paid_time)::date   AS dernier_paiement,
           COUNT(*)                 AS nb_paiements
    FROM silver.surge_payments p
    WHERE p.paid_time < DATE '2026-10-31'
      AND p.amount > 0
      AND p.payment_status = 'Processed'
      AND p.payment_kind IN ('Mobile Payment', 'Petty Cash')
    GROUP BY 1
),
paiements_upya AS (
    -- Paiements depuis la migration, par numéro de contrat
    SELECT t.contract_number        AS numero_contrat,
           MAX(t.payment_date)::date AS dernier_paiement,
           COUNT(*)                 AS nb_paiements
    FROM gold.unified_transactions t
    WHERE t.payment_date >= DATE '2026-10-31'
      AND t.amount > 0
      AND NOT COALESCE(t.ignore_payment, false)
    GROUP BY 1
)
SELECT c.rafraichi_le::date                       AS date_photo,

       -- Qui
       c.numero_contrat                           AS numero_compte,
       c.numero_kit                               AS numero_compteur,
       c.nom_client,

       -- Où le joindre
       c.telephone_1,
       c.telephone_2,
       u.region,
       u.sub_prefecture                           AS localite,

       -- Quel système
       c.produit                                  AS type_systeme,
       CASE WHEN c.produit ILIKE '%flex%'   THEN 'Z-SERIES (FLEX)'
            WHEN c.produit ILIKE '%primo%'
              OR c.produit ILIKE '%plus%'
              OR c.produit ILIKE '%class%'  THEN 'M-SERIES'
       END                                        AS product_series,
       c.date_activation,

       -- Quel retard
       c.statut_contrat,
       c.jours_retard,
       c.tranche_retard                           AS bucket_par,
       c.tranche_ordre,

       -- Quels montants, du contrat vers la dette
       c.valeur_contrat                           AS montant_creance,
       c.acompte,
       c.mensualite,
       c.total_paye,
       c.pct_rembourse,
       c.arriere                                  AS montant_impayes_echu,
       GREATEST(c.reste_a_payer - c.arriere, 0)   AS montant_non_echu,
       c.reste_a_payer                            AS solde_total_contrat,

       -- Quels paiements, historique SURGE et UPYA recollés
       GREATEST(ps.dernier_paiement, pu.dernier_paiement)  AS date_dernier_paiement,
       CURRENT_DATE - GREATEST(ps.dernier_paiement,
                               pu.dernier_paiement)        AS jours_depuis_dernier_paiement,
       COALESCE(ps.nb_paiements, 0)
         + COALESCE(pu.nb_paiements, 0)                    AS nb_paiements,

       -- Quel service après-vente
       CASE WHEN s.panne_non_resolue THEN 'Oui' END  AS panne_non_resolue,
       s.type_panne,
       s.date_declaration                         AS date_declaration_panne,
       s.anciennete_jours                         AS anciennete_panne_jours,
       s.nb_pannes_non_resolues,
       s.source_sav,

       -- Suivi interne, utile à nous, sans objet pour l'AAJ
       c.code_agent_recouvrement,
       c.agent_recouvrement
FROM recouvrement.contrats_neotci c
LEFT JOIN gold.unified_contracts u
       ON u.numero_origine = ltrim(c.numero_contrat, 'N')
LEFT JOIN gold.v_sav_contrat s
       ON s.numero_contrat = c.numero_contrat
LEFT JOIN paiements_surge ps
       ON ps.numero_compteur = c.numero_kit
LEFT JOIN paiements_upya pu
       ON pu.numero_contrat = c.numero_contrat
WHERE c.jours_retard >= 1;

COMMENT ON VIEW recouvrement.neotci_fichier_quotidien IS
    'Clients NEoTCI en retard (jours_retard >= 1), fichier quotidien dû à l''AAJ (contrat art. 2.3 et 4.1). Clé : numero_compte. date_photo = fraîcheur réelle des données.';


-- ----------------------------------------------------------------------------
-- 2. Contrôle de fraîcheur, pour l'abonnement interne
--    Une seule ligne. Si alerte vaut autre chose que 'OK', le fichier parti
--    à l'AAJ ce matin est périmé ou vide.
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW recouvrement.v_neotci_fichier_controle AS
SELECT MAX(date_photo)                                        AS date_photo,
       CURRENT_DATE - MAX(date_photo)                         AS retard_photo_jours,
       COUNT(*)                                               AS lignes,
       COUNT(*) FILTER (WHERE tranche_ordre BETWEEN 1 AND 6)  AS portefeuille_vivant,
       COUNT(*) FILTER (WHERE tranche_ordre = 7)              AS stock_180j_et_plus,
       SUM(montant_impayes_echu)                              AS arriere_total,
       CASE WHEN COUNT(*) = 0                        THEN 'ALERTE : fichier vide'
            WHEN CURRENT_DATE - MAX(date_photo) > 1  THEN 'ALERTE : données périmées'
            ELSE 'OK'
       END                                                    AS alerte
FROM recouvrement.neotci_fichier_quotidien;

COMMENT ON VIEW recouvrement.v_neotci_fichier_controle IS
    'Une ligne de contrôle du fichier quotidien AAJ : fraîcheur, volume, répartition vivant / stock 180j. Destiné à un abonnement Metabase interne.';


-- ============================================================================
-- CONTRÔLES
-- ============================================================================

-- 1. Volume et fraîcheur. Attendu au 21/12/2026 : 11 977 lignes,
--    1 583 en portefeuille vivant, 10 394 à 180 jours et plus, alerte 'OK'.
SELECT * FROM recouvrement.v_neotci_fichier_controle;

-- 2. Répartition par tranche, celle que NEoT suit (KPI-12).
SELECT bucket_par, COUNT(*) AS clients, SUM(montant_impayes_echu) AS arriere
FROM recouvrement.neotci_fichier_quotidien
GROUP BY 1
ORDER BY MIN(tranche_ordre);

-- 3. Complétude des champs que l'AAJ utilise pour travailler.
--    Un client sans téléphone ne peut pas être relancé par SMS ni appelé.
SELECT COUNT(*)                                            AS lignes,
       COUNT(*) FILTER (WHERE telephone_1 IS NULL)         AS sans_telephone,
       COUNT(*) FILTER (WHERE localite IS NULL)            AS sans_localite,
       COUNT(*) FILTER (WHERE product_series IS NULL)      AS sans_serie,
       COUNT(*) FILTER (WHERE numero_compteur IS NULL)     AS sans_compteur,
       COUNT(*) FILTER (WHERE date_dernier_paiement IS NULL) AS sans_dernier_paiement
FROM recouvrement.neotci_fichier_quotidien;

-- 3 bis. Pannes non résolues dans la liste, par ancienneté.
--    Attendu au 21/12/2026 : 281 clients marqués, tous par la source SURGE,
--    aucun de moins d'un an. Le jour où des tickets UPYA existeront pour ces
--    contrats, ils apparaîtront ici sans modification de la vue.
SELECT source_sav,
       COUNT(*)                                                  AS clients,
       COUNT(*) FILTER (WHERE anciennete_panne_jours <= 90)      AS moins_90j,
       COUNT(*) FILTER (WHERE anciennete_panne_jours > 365)      AS plus_1_an,
       MIN(date_declaration_panne)                               AS plus_ancienne
FROM recouvrement.neotci_fichier_quotidien
WHERE panne_non_resolue = 'Oui'
GROUP BY 1;

-- 4. Aperçu, pour relire la mise en forme avant le premier envoi.
SELECT * FROM recouvrement.neotci_fichier_quotidien
ORDER BY tranche_ordre, jours_retard DESC
LIMIT 20;
