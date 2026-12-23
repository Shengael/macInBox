# MacInBox

Une boîte à outils personnelle pour macOS, dans une seule entrée de la barre des menus. Le code est en Swift. Il utilise les frameworks système et se compile localement sans dépendances tierces.

## Compiler et ouvrir

macOS 14 ou ultérieur et Xcode ou les outils de ligne de commande Apple avec Swift 5.9 ou ultérieur. Depuis ce dossier :

```sh
./Scripts/build-app.sh
open dist/MacInBox.app
```

Le script signe l’app localement. Garde son chemin stable, par exemple en l’ouvrant depuis `dist`. Par défaut, la signature ad hoc dépend du binaire. Après une recompilation qui modifie le binaire, macOS peut encore afficher l’ancienne autorisation comme active tout en refusant la nouvelle compilation. Pour garder la même identité d’une compilation à l’autre, le script accepte une identité de signature déjà disponible via `MACINBOX_SIGN_IDENTITY`.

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
