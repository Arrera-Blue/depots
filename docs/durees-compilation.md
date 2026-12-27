# Durées de compilation (phase 3)

Mesurées le 27/12/2026 sur le VPS (6 cœurs, 11 Go de RAM, partagés avec le serveur mail
et les autres conteneurs). Fedora 44. L'aarch64 est émulé par QEMU (user-mode).

| Paquet | Type | x86_64 (rpmbuild) | aarch64 (rpmbuild) | Rapport | Total (dépendances + 2 arch.) |
|---|---|---|---|---|---|
| arrera-wallpapers | noarch | 40 s | — (pas de compilation ARM) | — | 83 s |
| abpm | natif C++ (libdnf5) | 26 s | 408 s (6 tâches, 4 Go) | ×16 | 903 s (15 min) |
| blue-hub | natif C++ (GTK 4, gtkmm) | 33 s | 753 s (2 tâches, 5 Go) | ×23 | 1158 s (19 min) |

## Observations

- La préparation (installation des dépendances dans le conteneur) pèse autant que la
  compilation en x86_64, et plusieurs minutes en aarch64 (dnf émulé).
- blue-hub a d'abord échoué en aarch64 avec 6 tâches et 4 Go : le compilateur C++ a été
  tué par manque de mémoire (`Killed signal terminated program cc1plus`). Réglage actuel
  pour l'ARM : 2 tâches, 5 Go (`ARRERA_BUILD_JOBS_ARM`, `ARRERA_BUILD_MEM_ARM`).
- Pas encore mesurés : `arrera-gnome-control-center` et `arrera-education-control-center`
  (dérivés de GNOME Control Center, beaucoup plus gros). En ARM, prévoir de l'ordre d'une
  à plusieurs heures chacun : à compiler la nuit.

## Estimation pour une recompilation complète

18 noarch (environ 1 à 2 min chacun) + 4 natifs (abpm, blue-hub, et les 2 control-center).
Hors control-center : environ 1 h. Avec les control-center : plusieurs heures, la nuit.
À mesurer précisément quand les control-center seront compilés.

## aarch64 sur GitHub Actions (machine ARM native)

Mesuré le 27/12/2026, après le passage de l'ARM sur GitHub (`docs/compilation-arm-github.md`).

| Paquet | x86_64 (VPS) | aarch64 GitHub, compilation seule | aarch64, attente comprise (lancement, file, vérifications) | Total | Avant (QEMU) |
|---|---|---|---|---|---|
| abpm | 26 s | 89 s (dépendances comprises) | 159 s | 241 s (4 min) | 903 s (15 min) |
