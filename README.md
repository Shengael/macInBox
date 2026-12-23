# MacInBox

Une boîte à outils personnelle pour macOS, dans une seule entrée de la barre des menus. Le code est en Swift. Il utilise les frameworks système et se compile localement sans dépendances tierces.

## Compiler et installer

macOS 14 ou ultérieur et Xcode ou les outils de ligne de commande Apple avec Swift 5.9 ou ultérieur. Depuis ce dossier :

```sh
./Scripts/build-app.sh --install
```

Cette commande compile MacInBox, l’installe dans `/Applications/MacInBox.app` et l’ouvre. Pour simplement compiler dans `dist/MacInBox.app` sans l’installer :

```sh
./Scripts/build-app.sh
open dist/MacInBox.app
```

Le script signe l’app localement en ad hoc (`-`) par défaut. Garde son chemin stable dans `/Applications`. Avec la signature ad hoc, le hash du binaire change à chaque recompilation ou mise à jour : macOS peut encore afficher l’ancienne autorisation comme active tout en refusant la nouvelle version. Pour garder la même identité d’une compilation à l’autre, passe une identité de signature disponible via `MACINBOX_SIGN_IDENTITY`.

## Lancement au démarrage et mises à jour GitHub

Dans **MacInBox → Réglages → Application** :

- **Lancer au démarrage de macOS** enregistre l’app comme élément d’ouverture via `SMAppService.mainApp` (disponible lorsque l’app est installée dans `/Applications` ou `~/Applications`).
- **Mises à jour GitHub** vérifie `https://api.github.com/repos/Shengael/macInBox/releases/latest` (au lancement puis périodiquement si l’option automatique est active, ou à la demande depuis le menu **Vérifier les mises à jour…**). L’app télécharge `MacInBox.zip`, vérifie l’identifiant et la signature Apple (`SecStaticCode`), remplace atomiquement le bundle et relance MacInBox. Si l’Accessibilité était active avant une mise à jour ad hoc et n’est plus accordée au redémarrage, les Réglages s’ouvrent automatiquement.

Pour publier une nouvelle version via GitHub Actions (`.github/workflows/release.yml`), pousse un tag `v*` :

```sh
git tag v0.2.0
git push origin v0.2.0
```

Le workflow compile un binaire universel (`arm64` + `x86_64`), génère `MacInBox.zip` et `MacInBox.zip.sha256` et publie la GitHub Release. Il signe en ad hoc par défaut et utilise un certificat si les secrets GitHub `MACOS_CERTIFICATE_P12` et `MACOS_CERTIFICATE_PASSWORD` sont configurés.

*Note sur Gatekeeper* : lors d’un premier téléchargement manuel depuis un navigateur d’une version ad hoc, macOS peut afficher une alerte. Utilise **Réglages Système → Confidentialité et sécurité → Ouvrir quand même** ou exécute `xattr -cr /Applications/MacInBox.app`.

Si MacInBox affiche **Autoriser…** alors que son entrée est active dans les réglages macOS, retire l’ancienne entrée ou réinitialise uniquement son autorisation d’Accessibilité :

```sh
/usr/bin/tccutil reset Accessibility local.macinbox.app
```

Dans **MacInBox → Réglages**, clique ensuite sur **Autoriser…**, active MacInBox dans **Confidentialité et sécurité → Accessibilité** (ou **Contrôle de l’appareil et accès aux données** selon la version de macOS), puis reviens cliquer sur **Actualiser**.

Pour réinitialiser l’autorisation des vignettes, quitte MacInBox, exécute la commande suivante puis rouvre l’app et clique sur **Autoriser les vignettes…**.

```sh
/usr/bin/tccutil reset ScreenCapture local.macinbox.app
```

## Utiliser MacInBox

- **Moniteur système**. Le haut du menu affiche la charge du CPU et du GPU avec leur température, la mémoire, la pression et le swap, les débits réseau et disque, l’espace libre, les ventilateurs et la batterie (temps restant, puissance, santé, cycles). Les réglages permettent d’afficher en plus le CPU, la mémoire, le GPU, la température ou le réseau à côté de `MacInBox` dans la barre. Le relevé a lieu toutes les 2 secondes, et seulement lorsque le menu est ouvert si aucune valeur n’est affichée dans la barre. Tout est lu localement, sans autorisation supplémentaire. Les ventilateurs sont en lecture seule. La température est la moyenne des capteurs que le Mac expose. Leurs noms ne sont pas documentés par Apple, donc la valeur peut différer de celle d’un autre outil ou manquer sur une nouvelle puce.
- **Anti-veille**. Clique sur **Empêcher la veille** pour empêcher la mise en veille du Mac en un clic (via `/usr/bin/caffeinate -w <pid>`), ou choisis une durée dans **Empêcher la veille pendant**. Une icône tasse s’affiche à côté de `MacInBox` dans la barre des menus tant que la session est active. Les réglages permettent de choisir la durée par défaut et de garder ou non l’écran allumé. La veille est automatiquement libérée lorsque la session se termine ou si MacInBox quitte.
- **Mode nettoyage**. Clique sur **Démarrer** pour rendre les écrans noirs pendant 120 secondes par défaut. Les cinq dernières secondes s’affichent en grand au centre de chaque écran. Le filtre bloque le clavier et les événements de pointage qu’il reçoit, y compris ceux d’une souris externe. Pour sortir plus tôt, maintiens **⌃⌥Échap** pendant 3 secondes. Les réglages permettent de choisir la durée et la combinaison. Le filtre est retiré à la fin de la session, à la fermeture de l’app et si macOS le désactive pendant la session. Les gestes gérés en dehors du filtre Quartz et les touches matérielles comme Touch ID ou le bouton d’alimentation dépendent du Mac.
- **Vue des fenêtres**. Ouvre-la depuis le menu ou active les raccourcis dans les réglages. Un **⌘Tab** bref revient à l’app précédente. Un **⌥Tab** bref passe à l’autre fenêtre de l’app active. Dans les deux cas, maintiens le modificateur pendant 160 ms après avoir appuyé sur **Tab** pour afficher les vignettes. Ajoute **⇧** pour reculer, relâche le modificateur pour choisir, ou utilise la recherche, les flèches, Entrée et Échap.
- **Barre des menus**. Tu peux masquer chaque outil dans les réglages. L’activation des raccourcis du sélecteur est indépendante de sa visibilité dans le menu.

L’Accessibilité permet de filtrer les entrées et de cibler les fenêtres. L’Enregistrement de l’écran permet d’afficher les aperçus. Les vignettes se règlent séparément. Si macOS réclame un redémarrage de l’app après l’octroi, quitte MacInBox puis rouvre-le. Les vignettes restent en mémoire, avec un maximum de 36 entrées et un rafraîchissement périodique lorsque le sélecteur est activé. Si la capture échoue pour une fenêtre, l’app peut afficher son dernier aperçu disponible ou son icône.

La liste inclut les fenêtres hors du Space actif que Quartz expose. La sélection passe par Accessibilité et, si nécessaire, par l’entrée correspondante du menu **Fenêtre**. Le résultat dépend de ce que chaque app expose et du comportement de Mission Control. MacInBox ne change aucun de ces réglages. Le cas à vérifier en priorité est une app ayant plusieurs fenêtres réparties entre un bureau et le plein écran.

## Organisation

- `MacInBox.swift` gère le menu, les autorisations et le cycle de vie.
- `Settings.swift` gère les préférences et la combinaison de sortie.
- `Input.swift` gère le filtre temporaire et les écrans noirs.
- `Picker.swift` et `Windows.swift` gèrent le sélecteur, l’inventaire et les aperçus.
- `Updater.swift` gère l’emplacement `/Applications`, le lancement au démarrage (`SMAppService`) et les mises à jour depuis GitHub Releases.
- `Caffeine.swift` gère l’anti-veille autour de `caffeinate`.
- `SystemMonitor.swift` gère les mesures système et leur affichage dans le menu.
- `SMC.swift` lit les températures et les ventilateurs.

Les méthodes de mesure du moniteur système s’inspirent de [Stats](https://github.com/exelban/stats) de Serhiy Mytrovtsiy (licence MIT).
