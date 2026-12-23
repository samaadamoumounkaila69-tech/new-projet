# new-projet
new
SAMA-CHINA MARKET : guide de mise en ligne (version 2)
Marketplace multi-boutiques avec :
5 langues : français, anglais, espagnol, chinois, arabe (lecture de droite à gauche automatique)
5 devises : USD, EUR, FCFA (XOF), yuan (CNY), dirham (AED), choisies par l'acheteur en haut de page
Paiement en ligne par carte bancaire et Mobile Money avec Flutterwave
Messagerie en temps réel, espace vendeur, administration
Hébergement gratuit : Supabase (base de données, comptes, fonctions de paiement) + Netlify (site) + GitHub (code).
Fichiers :
index.html : tout le site
schema.sql, v3.sql, v4.sql, v5.sql : base de données, à exécuter dans cet ordre dans Supabase (nouvelle installation uniquement ; une base déjà à jour n'a rien à relancer)
supabase/functions/ : les 3 fonctions de paiement (create-payment, verify-payment, flutterwave-webhook) ne sont PAS dans ce dépôt
README.md : ce guide
Étape 1 : Supabase (base de données)
Créez un projet sur https://supabase.com.
SQL Editor → New query : exécutez schema.sql, puis v3.sql, v4.sql et v5.sql, un par un. Après v3.sql, ne relancez plus schema.sql.
Authentication → Providers → Email : pour tester, désactivez Confirm email.
Project Settings → API : copiez le Project URL et la clé anon public, puis collez-les en haut du script de index.html (SUPABASE_URL, SUPABASE_ANON_KEY). Ne copiez jamais la clé service_role dans le site.
Étape 2 : GitHub et Netlify (site en ligne)
Déposez tous les fichiers dans votre dépôt GitHub.
Sur https://netlify.com : Add new site → Import an existing project → GitHub, laissez les champs de build vides, Deploy.
Notez l'adresse du site (par exemple https://sama-china-market.netlify.app) : elle sert à l'étape 4.
Étape 3 : compte administrateur
Sur le site, créez un compte avec assalamgroupe8@gmail.com.
Dans Supabase → SQL Editor :
update public.profiles set role = 'admin' where email = 'assalamgroupe8@gmail.com';
Reconnectez-vous : le menu Admin apparaît.
Étape 4 : paiement en ligne Flutterwave
4.1 Compte Flutterwave
Créez un compte marchand sur https://flutterwave.com et faites valider votre entreprise (c'est Flutterwave qui l'exige pour recevoir de l'argent réel).
Commencez en mode test : le tableau de bord donne une clé secrète de test (FLWSECK_TEST-...) et des cartes de test.
Dans Settings → API, copiez votre Secret key.
Dans Settings → Webhooks, choisissez un Secret hash (un mot de passe long de votre choix) et gardez-le pour l'étape 4.3. L'adresse du webhook se renseigne à l'étape 4.4.
4.2 Déployer les 3 fonctions
Choisissez l'une des deux méthodes.
Méthode A : depuis le navigateur (sans installation)
Supabase → Edge Functions → Deploy a new function → Via Editor.
Créez 3 fonctions avec exactement ces noms : create-payment, verify-payment, flutterwave-webhook. Pour chacune, collez le contenu du fichier index.ts correspondant et déployez.
Ouvrez la fonction flutterwave-webhook → réglages → désactivez Verify JWT (elle doit être publique). Laissez-le activé pour les deux autres.
Méthode B : avec la CLI Supabase
supabase link --project-ref VOTRE_REF
supabase functions deploy create-payment
supabase functions deploy verify-payment
supabase functions deploy flutterwave-webhook --no-verify-jwt
4.3 Secrets
Supabase → Edge Functions → Secrets (ou supabase secrets set NOM=valeur) :
Nom
Valeur
FLW_SECRET_KEY
votre clé secrète Flutterwave
FLW_WEBHOOK_HASH
le Secret hash choisi à l'étape 4.1
SITE_URL
l'adresse de votre site, sans / final
4.4 Webhook
Dans Flutterwave → Settings → Webhooks, mettez l'URL : https://VOTRE_REF.supabase.co/functions/v1/flutterwave-webhook
4.5 Test
Créez un vendeur, une boutique, un produit, approuvez la boutique depuis Admin.
Avec un compte acheteur, commandez, choisissez Payer en ligne, utilisez une carte de test Flutterwave.
Au retour, la commande passe à Payée. Le menu Admin → Paiements montre la transaction.
Quand tout fonctionne, remplacez la clé de test par la clé réelle.
Devises et langues
Les vendeurs saisissent leurs prix en USD ; chaque acheteur voit les prix convertis dans la devise choisie.
Les taux fournis sont indicatifs. Mettez-les à jour dans Admin → Devises (nombre d'unités pour 1 USD). Le taux est figé dans chaque commande au moment de l'achat.
Le paiement en ligne est débité en USD, EUR ou XOF. Pour CNY et AED, l'acheteur voit les prix dans sa devise mais le débit se fait en USD (le site l'indique avant de payer). Vérifiez dans votre compte Flutterwave les devises acceptées et ajustez la liste PAYABLE dans create-payment/index.ts et PAYABLE_CURRENCIES dans index.html.
Les textes du site sont traduits ; les noms et descriptions de produits restent dans la langue écrite par le vendeur.
Points importants avant d'ouvrir au public
L'argent arrive sur VOTRE compte Flutterwave, pas chez les vendeurs. Il n'y a pas de répartition automatique : vous reversez aux vendeurs vous-même, avec votre commission. Flutterwave propose des sous-comptes pour automatiser cela plus tard.
Les commandes payées en ligne restent au statut « Nouvelle » ; le vendeur la fait avancer (Confirmée, Expédiée, Livrée). Aucun remboursement automatique n'est prévu.
Un vendeur ne peut modifier que le statut de livraison de ses commandes (ni montant ni statut de paiement).
Offre gratuite Supabase : un projet inactif une semaine est mis en pause (réactivation en un clic).