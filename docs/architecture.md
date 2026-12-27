# Cloison — Architecture technique complète

## 1. Vision, base technique et principes

* **Objectif :** navigateur web multi-OS axé sur la vie privée et le cloisonnement fort, inspiré en principes uniquement par l’ergonomie épurée (façon Brave), le routage/isolation Tor (façon Tor Browser), la standardisation des profils (façon Mullvad Browser) et la lisibilité des contextes isolés (façon Qubes OS), sans copier de marques ni mélanger des moteurs incompatibles.
* **Cibles :**
* **Priorité v1 :** **Linux (x86_64)** (premier hôte de build et de compilation croisée Android), **Windows**, **Android**.
* **Étapes ultérieures :** **macOS** (anticipation de la sandbox, signature et notarisation Apple) et **iOS** (hors périmètre moteur Chromium direct en v1 en raison des contraintes WebKit hors cadres réglementaires spécifiques type DMA dans l’UE).


* **Stratégie de code :** dépôt léger de patchs atomiques et ordonnés appliqué au-dessus des versions **stables de Chromium pur** (modèle type `ungoogled-chromium`), sans historique Git monolithique ni binaires dans le dépôt.

---

## 2. Vue d’ensemble des modules (M0 à M7)

| ID | Module | Rôle principal | Couche Chromium / Emplacement | Portée v1 |
| --- | --- | --- | --- | --- |
| **M0** | `core-hardened` | Socle Chromium pur durci, substitution `.invalid`, verrou DNS `.invalid`, chrome natif coloré | `args.gn`, `patches/core/`, `HostResolver`, UI native (Views/Aura PC, Toolbar Android) | Linux, Win, Android |
| **M1** | `privacy-core` | Socle fixe permanent d’anti-pistage, zéro télémétrie et anti-fingerprinting uniformisé | `NetworkService`, Blink, `ContentSettings`, moteur de filtres natif C++/Rust | Linux, Win, Android |
| **M2** | `net-router` | Routage hybride : direct/DoH, proxy authentifié (tunnel/double saut), Tor *fail-closed* | `NetworkContext` isolés + démon Tor officiel supervisé | Linux, Win, Android |
| **M3** | `compartment-engine` | Conteneurs persistants (`Profile` dédiés) et sessions jetables/Tor (`OTRProfileID` uniques) | `Profile`, `OTRProfileID`, *tab discarding* | PC : complet ; Android v1 : 1 profil + OTR |
| **M4** | `ext-guard` | Extensions Chromium encadrées, `update_url`/blocklist coupés, `.crx` via Tor/proxy, interdit en OTR | Chargeur d’extensions / frontière `Profile` | Linux, Win (Android v1 sans) |
| **M5** | `search-hub` | Moteurs locaux, icônes statiques embarquées, suggestions/OpenSearch off, raccourcis `@` (`@google` sans IA) | Omnibox / `TemplateURL` / ressources compilées | Linux, Win, Android |
| **M6** | `matrix-filter` | Matrice experte optionnelle (off par défaut) origine vers destination dans `NetworkService` | `NetworkService`, `RestrictedCookieManager`, en-têtes HTTP/redirections, CSP | Linux, Win (Android v2) |
| **M7** | `release-ops` | CI légère (`cron`, SHA-256 `.h` avant patch, `git apply` séquentiel), build/E2E dédiés, updater TUF, refresh listes | GitHub Actions gratuit + runner dédié + clé racine hors ligne | Transverse |

**Chaîne de traitement d’une requête :** Chrome natif (**M0**) → Contexte/Profil actif (**M3**) et Recherche (**M5**) → Verrous fixes (**M1**) et Matrice optionnelle (**M6**, dans `NetworkService`) → Routeur réseau isolé (**M2**) → Sortie directe/DoH, proxy tunnel local, ou démon Tor *fail-closed* (avec blocage immédiat `.invalid` avant sortie OS).

---

## 3. Spécification détaillée par module

### M0 — `core-hardened` (Socle durci & chrome de confiance)

* **Élagage dès la compilation (Chromium pur uniquement) :**
* **Télémétrie et expérimentation :** UMA/UKM, RLZ, Crashpad, rapports d’erreurs, *Field Trials / Variations*.
* **Services Google et cloud :** OAuth/signin, Sync, GCM/FCM, traduction et correction orthographique distantes, pings Safe Browsing (remplacés par listes locales statiques ou proxy), promotions NTP, *doodles*.
* **IA et API publicitaires intégrées :** *Optimization Guide*, téléchargement de modèles embarqués, API publicitaires intégrées (*Privacy Sandbox*).
* **WebRTC conservé compilé** (API web standard) et bridé par politique dans M1/M2 afin de ne pas casser les usages légitimes.
* *(Les fonctions propres à Brave comme récompenses, portefeuille crypto, actualités, VPN intégré ou appels vidéo propriétaires n’existent pas dans Chromium brut et ne font pas partie de la liste de retrait.)*


* **Règles GN (plateformes propres) :**
* Aucun `import("//cloison/...")` dans `args.gn` (`//` pointe vers `src/` Chromium, pas vers le dépôt `cloison`). Le script de build concatène `config/common/args.base.gn` + `config/<os>/args.gn`.
* Aucune condition `if (!is_android)` dans `args.gn` (GN évalue `args.gn` avant `BUILDCONFIG.gn`). Les drapeaux variables par OS (ex. `enable_extensions`) résident uniquement dans les fichiers plateforme (`linux/`, `windows/`, `android/`).
* Réglages de base : `safe_browsing_mode = 0`, `enable_mdns = false`, `enable_widevine = false`, `disable_fieldtrial_testing_config = true`, `proprietary_codecs = false`, `ffmpeg_branding = "Chromium"`, clés Google vidées.
* Vérification systématique par `gn gen out/Default --fail-on-unused-args` et export d’audit `gn_audit.txt` (`gn args --list --short`) à chaque montée de version Chromium.


* **Substitution de domaines et blocage `.invalid` :**
* **Ordre impératif dans `apply_patches.sh` :** appliquer `patches/series` **en premier**, puis lancer `scripts/substitute_domains.py` **en second** (évite de casser les lignes de contexte des patchs).
* **Portée restreinte (`domain_scope.txt`) :** uniquement les dossiers ciblés (`chrome/`, `components/`, `net/`, `services/`, `google_apis/`), en excluant tests, binaires et `third_party/` (hors exceptions identifiées).
* **Règles précises (`domain_substitution.list`) :** remplacer uniquement les **endpoints réseau sortants** (jamais les prédicats de classification, listes HSTS ou exceptions de sécurité) par des sous-domaines lisibles en **`*.cloison.invalid`** (RFC 6761) — jamais par des adresses locales susceptibles d’entrer en collision.
* **Verrou `HostResolver` :** intercepter l’ensemble du TLD **`.invalid`** avant tout appel au résolveur OS ou à un proxy et renvoyer immédiatement `ERR_NAME_NOT_RESOLVED` (certains routeurs transmettent `.invalid` à l’extérieur).


* **Chrome natif de confiance (façon Qubes OS) :**
* Bordure colorée, badge réseau et étiquette de conteneur dessinés **exclusivement dans le chrome natif** (Views/Aura sur PC, Toolbar native sur Android), hors du viewport de rendu web, afin qu’une page ne puisse jamais imiter un cadre de confiance.



---

### M1 — `privacy-core` (Socle fixe permanent)

Actif en permanence, même en mode rapide, pour viser les catégories réalistes de PrivacyTests.org :

* **Partitionnement réseau et stockage :** isolement par site de premier niveau (`NetworkAnonymizationKey`) des cookies, caches HTTP, caches DNS, sockets TCP/TLS, `localStorage`, IndexedDB et Service Workers.
* **HTTPS strict :** mode `HTTPS-Only` avec mise à niveau automatique et écran d’avertissement/blocage explicite sur HTTP en clair.
* **Blocage natif :** moteur de filtrage en C++ ou Rust compilé directement dans le processus *Browser* / `NetworkService` (pas comme une extension), alimenté par des listes statiques embarquées et signées (pisteurs, publicités, pixels tiers).
* **Nettoyage d’URL et GPC :** suppression déterministe des paramètres de suivi connus sur les navigations et sous-requêtes ; envoi systématique de `Sec-GPC: 1` et de `navigator.globalPrivacyControl = true`.
* **WebRTC et silence réseau :** politique `disable_non_proxied_udp` active par défaut en mode normal (aucune fuite IP locale/publique hors tunnel) ; coupure des pings silencieux Chromium (portail captif, NTP, logos distants, mises à jour de composants Google).
* **Anti-fingerprinting par uniformisation :** réduction d’entropie sur `User-Agent`, `Client Hints`, API capteurs, précision temporelle et polices système exposées, selon deux profils cohérents :
* **Standardisé rapide** (mode normal — compromis compatibilité web).
* **Uniforme strict** (mode Tor — alignement maximal entre utilisateurs Cloison).



---

### M2 — `net-router` (Couche réseau modulable / hybride)

Basée sur des instances **`NetworkContext`** strictement isolées :

* **Mode normal rapide :**
* Connexion directe avec DNS chiffré (DoH/DoT configurable), **ou**
* **Proxy local SOCKS5/HTTP authentifié** vers un client VPN externe (tunnel chiffré ou double saut). Ne pas embarquer de protocole VPN propriétaire réduit la surface d’attaque et évite de dupliquer la logique noyau Windows/Linux/Android.


* **Fenêtre privée Tor (*fail-closed*) :**
* **Démon Tor officiel indépendant :** processus fils supervisé sur PC, ou `ForegroundService` persistant (notification active) sur Android. Aucune réimplémentation du protocole Tor dans Chromium.
* **Isolation de flux :** identifiants SOCKS5 uniques par onglet ou domaine éphémère afin de forcer des circuits Tor distincts.
* **Mode *fail-closed* strict :** si le démon Tor ou le socket SOCKS5 local s’interrompt, **aucun repli direct** n’est autorisé ; toutes les requêtes TCP, WebSocket et résolutions DNS échouent immédiatement.
* **DNS déporté :** résolution effectuée côté proxy/tunnel SOCKS5 distant, jamais via le résolveur OS.
* **Verrous Tor complémentaires :** blocage total de WebRTC, IPv6 direct, mDNS et QUIC/HTTP3 (UDP hors tunnel) ; extensions désactivées ; langue, fuseau horaire UTC et *letterboxing* verrouillés sur PC ; interception explicite des schémas externes (`mailto:`, `tel:`, intents Android) avant ouverture.



---

### M3 — `compartment-engine` (Conteneurs & onglets éphémères)

* **Choix structurel (`Profile` vs `StoragePartition`) :** dans Chromium, historique, favicons, *autofill*, mots de passe, permissions (`HostContentSettingsMap`), téléchargements, restauration de session et `ExtensionSystem` vivent au niveau `BrowserContext` / `Profile`. Utiliser de vrais **`Profile` dédiés** évite de patcher lourdement 7 à 8 `BrowserContextKeyedService` à chaque rebase Chromium (**M7**), avec un *tab discarding* agressif et une limite douce de conteneurs simultanément actifs pour contenir la RAM.
* **Conteneurs persistants (PC) :**
* **Règle UI v1 :** **1 fenêtre colorée = 1 `Profile`** (aucun patch invasif de `TabStripModel` pour mélanger deux conteneurs dans la même barre d’onglets).
* Politique réseau assignable par conteneur (ex. « Google » en direct, « Achats » via tunnel) et identifiant visuel persistant.


* **Fenêtres Tor et onglets éphémères :**
* **Jamais le profil Incognito primaire partagé.** Création explicite de profils **OTR non primaires** via un **`OTRProfileID` unique** par session Tor ou par contexte éphémère.
* Destruction explicite (`DestroyOffTheRecordProfile`) et fermeture immédiate des sockets TLS/HTTP à la fermeture du dernier onglet associé.
* Blocage des écritures résiduelles (téléchargements silencieux, cache shader partagé, *crash dumps*).


* **Frontière d’isolation :**
* **Global (partagé) :** raccourcis UI, thèmes, listes statiques M1.
* **Strictement cloisonné (jamais partagé) :** cookies, stockage DOM, caches réseau, sessions TLS, identifiants/*autofill*, historique, favicons, presse-papiers automatique, permissions site, téléchargements, extensions.


* **Portée Android v1 :** **1 profil persistant standard + profils OTR uniques** (Tor / éphémère), le cycle de vie multi-`Profile` persistant étant trop fragile sur Android pour la v1.
* **Chiffrement au repos (note doc) :** `os_crypt` ne chiffre que les *secrets* (cookies, mots de passe via le trousseau OS ; sous Linux minimaliste sans trousseau actif, repli possible sur une clé interne statique), **pas** l’intégralité des bases SQLite d’historique ni du cache. La protection physique repose sur le chiffrement disque de l’OS.

---

### M4 — `ext-guard` (Extensions Chromium encadrées)

* **Portée v1 :** PC (**Linux et Windows**) ; non inclus sur Android v1.
* **Neutralisation des fuites d’inventaire :**
* Retrait des appels automatiques au Chrome Web Store et des appels distants vers la **blocklist** d’extensions Chromium (révocations intégrées à l’index signé M4).
* Neutralisation du mécanisme **`update_url`** dans `manifest.json` et des pings de vérification CRX (évite de révéler périodiquement la liste des ID installés).


* **Distribution et téléchargement `.crx` :**
* Liste blanche signée (téléchargement de l’index complet sans exposer les extensions installées) ou chargement local vérifié.
* Routage des téléchargements `.crx` par **Tor (1 circuit isolé par `.crx`) ou proxy**, ou empaquetage d’une petite sélection intégrée.
* **UX réseau :** afficher un indicateur d’état visible (*« Téléchargement via Tor… »*) avec option proxy ou annulation si le réseau bloque ou ralentit le bootstrap Tor en mode normal.


* **Sécurité et empreinte :**
* Permissions d’accès aux sites réglées **au clic** par défaut.
* Stratégie **Manifest V3** (le filtrage avancé étant assuré nativement par M1, pas de dette MV2).
* **Exclusion OTR côté moteur :** blocage strict dans le chargeur de `Profile` pour tout profil OTR, **sans tenir compte** du champ `"incognito"` du `manifest.json`.
* Avertissement clair avant installation sur l’impact sur l’empreinte numérique et la latence DOM.



---

### M5 — `search-hub` (Moteurs de recherche & raccourcis `@`)

* **Configuration embarquée :** table JSON locale signée (`config/common/search/search_engines.json`) incluant DuckDuckGo, Brave Search, Qwant et options personnalisables ou sans pub (ex. OpenSearch / SearXNG).
* **Silence réseau strict :**
* **Favicons locaux statiques** (SVG/PNG embarqués dans les ressources compilées) — aucune requête réseau d’icône, même via Tor.
* **Suggestions automatiques désactivées par défaut** (aucune frappe envoyée avant validation).
* **Auto-découverte OpenSearch désactivée** (neutralisation des balises `<link rel="search">` passives).


* **Raccourcis `@` configurables :**
* Retrait des entrées Google codées en dur.
* **`@google`** embarque une option **cochée par défaut pour masquer les résultats IA** (paramètre serveur `udm=14` conservé **éditable** dans l’interface, avec avertissement qu’il peut être modifié par Google sans préavis).


* **Mode Tor :** toutes les requêtes passent obligatoirement par le `NetworkContext` Tor, avec alerte ou bascule vers un moteur compatible Tor / adresse `.onion` officielle lorsque le moteur choisi bloque les nœuds de sortie.

---

### M6 — `matrix-filter` (Matrice experte origine vers destination)

* **Activation :** mode expert **désactivé par défaut** (PC en v1, Android en v2) afin de préserver la simplicité et éviter de fragmenter le profil standard.
* **Clé d’origine :** indexation sur le **site de premier niveau (`top_frame_origin`)** pour rester cohérent avec `NetworkAnonymizationKey` (`A → B → C` est gouverné par `A`).
* **Catégories contrôlées :**
1. **Pixels et images de suivi** *(combinaison domaine tiers + listes M1 ou blocage global des images tierces, le type réseau seul ne distinguant pas un pixel 1×1 d’une image légitime)*.
2. **Scripts** (externes, *inline*, `eval()` et workers).
3. **Traceurs publicitaires / analytiques.**
4. **Cookies internes vs externes.**


* **Architecture d’exécution dans `NetworkService` (pas d’IPC par sous-ressource) :**
* Matrice compilée en un *snapshot* compact en lecture seule, poussé via Mojo ou mémoire partagée lors d’un changement de règle.
* **HTTP + JavaScript unifiés :** contrôle des en-têtes `Cookie` / `Set-Cookie` (y compris sur **chaque redirection `301`/`302`/`307`/`308`**) **et** branchement sur **`RestrictedCookieManager`** (`document.cookie` et Cookie Store API).
* **Scripts *inline*, `eval()` et workers :** injection d’une politique **CSP** stricte sur les réponses HTML ainsi que sur les **`Worker`, `SharedWorker` et `ServiceWorker`** (l’intersection HTTP de plusieurs en-têtes CSP ne peut que durcir la politique du site).
* **Résilience au redémarrage de `NetworkService` :** initialisation en état **fail-closed** avec une **file d’attente bornée** (taille et délai max) le temps que le processus *Browser* confirme l’envoi du *snapshot* (même si M6 est désactivé), afin d’éviter les erreurs de chargement intempestives sans ouvrir de fenêtre de fuite.


* **Ordre strict de priorité :**
1. Verrous fixes non débrayables M1/M2 (Tor *fail-closed*, zéro WebRTC, blocage `.invalid`).
2. Règles explicites de la matrice M6 (listes blanches/noires utilisateur).
3. Listes statiques intégrées du socle M1.
4. Politique par défaut du conteneur actif.



---

### M7 — `release-ops` (Maintenance, tests E2E & auto-updater)

* **Étage 1 — Veille légère (GitHub Actions gratuit, `cron` quotidien, sans compilation) :**
* Vérifie les nouvelles releases stables Chromium (Chromium Dash) et ignore si déjà à jour ou si `bump/chromium-<version>` existe déjà.
* *Sparse checkout* ciblé (`--depth 1 --filter=blob:none --no-checkout`, motifs `--no-cone` ancrés par `/` transmis par `--stdin`). *(Plan B : téléchargement ciblé via API Gitiles `?format=TEXT` en base64 si le partial clone est bridé.)*
* **Empreintes SHA-256 de `watched_headers.txt` calculées *avant* `git apply`**, avec chemins relatifs `(cd "$WORKDIR" && sha256sum "$hdr")`, pour détecter les dérives d’API `.h` sans faux positifs.
* **Application séquentielle** des patchs (`git apply`, pas `--check` isolé) dans le checkout jetable afin d’éviter les faux conflits entre patchs successifs.
* Ouverture automatique d’une PR diagnostique avec les libellés `chromium-bump`, `patch-conflict`, `header-drift` (si présents dans le dépôt).


* **Étage 2 — Build complet & tests E2E (runner dédié / VM cloud) :**
* Seule étape capable de détecter les changements de signatures C++ / ABI. Cache `sccache`/`ccache` sur SSD rapide, isolé des PR externes non fiables.
* **Suite automatisée obligatoire :**
* Fuites DNS, WebRTC / STUN / mDNS / IPv6 / QUIC.
* **Linux (`ip netns` + `tcpdump`) :** arrêt brutal du démon Tor en navigation active → **zéro paquet** sortant hors boucle locale.
* **Android :** sortie de veille (*Doze*) et bascule Wi-Fi ↔ données mobiles pour valider la résilience du service Tor et du verrou *fail-closed*.
* Étanchéité inter-conteneurs (cookies, stockage DOM, caches, historique, *autofill*).
* Matrice M6 : blocage simultané de `Set-Cookie` (y compris sur redirections), `document.cookie`, scripts *inline* et `SharedWorker`.
* Silence réseau : `update_url` des extensions, favicons M5 et domaines `.invalid`.




* **Étage 3 — Auto-mise à jour anti-rejeu (modèle type TUF) :**
* Métadonnées signées avec version strictement croissante, **date d’expiration** (anti-gel), rotation de clés et **clé racine conservée hors ligne** (jamais sur le runner de build).
* **Windows :** binaires Authenticode + *updater* incrémental sans UUID client.
* **Android :** APK signé avec clé dédiée stable + mise à jour intégrée ou dépôt compatible F-Droid.
* **Linux :** paquets natifs, Flatpak ou AppImage signés (GPG / `minisign`).
* Vérification configurable via Tor/proxy, sans télémétrie, avec alerte explicite en cas d’échec ou de version en retard.


* **Données de sécurité statiques :** rafraîchissement automatique dans M7 des listes figées par l’arrêt du `ComponentUpdater` (révocation de certificats **CRLSet / PKI Metadata**, **`HSTS preload`**, listes M1 et anti-phishing).

---

## 4. Structure de référence du dépôt `cloison`

```text
cloison/
├── .gitignore                        # Exclut src/, out/, clés privées, *.pcap, *.rej, *.orig, *.crx (!*.pub)
├── LICENSE
├── README.md
├── chromium_version.txt              # Tag stable exact Chromium Linux
├── docs/
│   └── architecture.md               # Le présent document gelé
├── config/
│   ├── common/
│   │   ├── args.base.gn              # Drapeaux GN communs (sans variables dépendantes de l'OS)
│   │   ├── domain_scope.txt          # Dossiers autorisés pour substitute_domains.py
│   │   ├── domain_substitution.list  # Endpoints réseau -> *.cloison.invalid
│   │   ├── watched_headers.txt       # En-têtes .h critiques surveillés
│   │   ├── watched_headers.sha256    # Baseline générée/mise à jour par la CI
│   │   └── search/                   # M5 : search_engines.json + icônes locales SVG/PNG
│   ├── linux/
│   │   └── args.gn                   # target_os="linux", enable_extensions=true (sans import)
│   ├── windows/
│   │   └── args.gn                   # Placeholder v1 Windows
│   └── android/
│       └── args.gn                   # Placeholder v1 Android (enable_extensions=false)
├── patches/
│   ├── series                        # Ordre strict d'application des patchs atomiques
│   ├── core/                         # M0 : neutr. Google, HostResolver .invalid, bordure Qubes
│   ├── privacy/                      # M1 : filtres natifs, GPC, WebRTC, uniformisation
│   ├── net-router/                   # M2 : proxy local, démon Tor fail-closed
│   ├── compartments/                 # M3 : OTRProfileID uniques, 1 fenêtre = 1 Profile
│   ├── extensions/                   # M4 : update_url/blocklist coupés, exclusion OTR
│   ├── search/                       # M5 : OpenSearch off, favicons locaux
│   └── matrix/                       # M6 : snapshot NetworkService, CSP, RCM
├── scripts/
│   ├── sync_and_check.sh             # Sparse checkout + SHA-256 .h avant patch + git apply séquentiel
│   ├── apply_patches.sh              # patches/series PUIS substitute_domains.py (--skip-if-applied)
│   ├── build_linux.sh                # Fusion args.gn + gn gen --fail-on-unused-args + autoninja
│   └── substitute_domains.py         # Substitution ciblée vers *.cloison.invalid
├── tests/
│   └── netns/                        # M7 : scénarios ip netns + tcpdump
└── .github/
    └── workflows/
        └── check-chromium-stable.yml # Cron quotidien léger + ouverture de PR

```

---

## 5. Compromis techniques et limites connues

| Domaine | Limite ou compromis | Mitigation retenue |
| --- | --- | --- |
| **Empreinte en mode Tor** | Un moteur Chromium (Blink/V8) **ne se fond pas** dans le même groupe d’anonymat que Tor Browser (Gecko/SpiderMonkey). | Documentation honnête ; uniformisation stricte entre utilisateurs Cloison en mode Tor sans promettre l’anonymat exact de Tor Browser. |
| **Paradoxe M4 / M6** | Ajouter des extensions ou personnaliser la matrice origine vers destination rend l’empreinte plus singulière. | M6 désactivé par défaut ; avertissement avant installation d’extension ; tout coupé automatiquement en contexte OTR/Tor. |
| **Android** | Pas d’extensions desktop ; gestion batterie (*Doze*) tuant le démon Tor ; RAM élevée en multi-`Profile` ; *letterboxing* peu ergonomique sur petit écran ; Web Push sans FCM ; distribution hors Play Store. | Filtrage natif M1 sans extensions ; Tor en `ForegroundService` ; 1 profil + OTR uniques en v1 ; APK signé avec updater dédié ou dépôt F-Droid. |
| **Maintenance (*patch gap*)** | Chromium modifie fréquemment ses API internes (`NetworkService`, `content/browser`). Un retard expose davantage qu’un navigateur à jour. | Patchs minimaux et atomiques ; surveillance `.h` précoce ; cible inférieure à 48–72 h sur les correctifs haute sévérité. |
| **macOS & iOS** | Signature/notarisation macOS complexe avec démon Tor ; contrainte WebKit sur iOS hors cadres réglementaires spécifiques (type DMA UE). | Différer macOS après la v1 Linux/Win/Android ; ne pas prévoir de portage Chromium direct global sur iOS en v1. |
| **Chiffrement au repos** | `os_crypt` ne protège pas les bases SQLite d’historique/cache et peut retomber sur une clé statique sous Linux sans trousseau. | Informer explicitement l’utilisateur que la protection physique repose sur le chiffrement disque de l’OS. |
| **Services tiers & UX** | Sans Safe Browsing Google, sans Widevine par défaut (pas de streaming HD DRM), CAPTCHA fréquents via Tor, paramètre `udm=14` susceptible de changer, pas de sync cloud en v1. | Listes locales anti-phishing ; Widevine absent/opt-in hors Tor ; `udm=14` modifiable en config ; sync E2EE différée après v1. |
