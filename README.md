# Dépôt RPM Arrera Blue

Ce dépôt Git contient tout ce qu'il faut pour **compiler, signer et publier les paquets
d'Arrera Blue** sur [repos.arrera-software.fr](https://repos.arrera-software.fr). Ce
dépôt RPM, signé et hébergé par Arrera, remplace les deux dépôts COPR
(`arrera-software/arrera-blue` et `arrera-software/education-suite`).

- **Versions de Fedora :** Fedora 44 (Arrera Blue 2026, en développement), puis Fedora 46
  (Arrera Blue 2027).
- **Architectures :** `x86_64` et `aarch64`. Un paquet n'est jamais publié pour une seule
  des deux.
- **Signature :** tous les paquets et les métadonnées du dépôt sont signés avec la clé
  Arrera Blue Repository.
- **Canaux :**
  - **`testing`** : les nouvelles versions arrivent ici d'abord.
  - **`stable`** : seul le responsable du projet y promeut les paquets, après test.

> **État actuel :** seul le canal `testing` de Fedora 44 contient des paquets. Il sert
> aux tests et n'est pas encore destiné à un usage quotidien.

## Installer le dépôt (Fedora 44, canal testing)

### 1. Ajouter le dépôt

```bash
sudo tee /etc/yum.repos.d/arrera-testing.repo <<'EOF'
[arrera-testing]
name=Arrera Blue $releasever - testing
baseurl=https://repos.arrera-software.fr/testing/$releasever/$basearch/
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://repos.arrera-software.fr/RPM-GPG-KEY-arrera
EOF
```

`gpgcheck=1` et `repo_gpgcheck=1` sont obligatoires : dnf vérifie alors la signature de
chaque paquet et des métadonnées du dépôt. Ne les désactivez jamais.

### 2. Vérifier la clé

Au premier usage, dnf demande d'importer la clé. **N'acceptez que si l'empreinte
affichée est exactement celle-ci :**

```
 UserID     : "Arrera Blue Repository <blue@arrera-software.fr>"
 Fingerprint: AB5BF52C18EE93762B71AF7F3D4EE448E3256DB6
 From       : https://repos.arrera-software.fr/RPM-GPG-KEY-arrera
```

Pour la vérifier avant toute installation :

```bash
curl -s https://repos.arrera-software.fr/RPM-GPG-KEY-arrera | gpg --show-keys
```

### 3. Installer des paquets

```bash
sudo dnf install abpm blue-hub
```

Pour voir ce que propose le dépôt :

```bash
dnf --repo=arrera-testing list --available
```

### Paquets de débogage (facultatif)

Les paquets `-debuginfo` et `-debugsource` sont dans un dépôt à part :

```bash
sudo tee /etc/yum.repos.d/arrera-testing-debug.repo <<'EOF'
[arrera-testing-debug]
name=Arrera Blue $releasever - testing - debug
baseurl=https://repos.arrera-software.fr/testing/$releasever/debug/$basearch/
enabled=0
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://repos.arrera-software.fr/RPM-GPG-KEY-arrera
EOF
sudo dnf --enablerepo=arrera-testing-debug install abpm-debuginfo
```

### Retirer le dépôt

```bash
sudo rm /etc/yum.repos.d/arrera-testing.repo
```

Les paquets déjà installés restent en place ; retirez-les avec `sudo dnf remove <paquet>`.

Plus tard, un paquet `arrera-release` installera automatiquement la configuration du dépôt
et sa clé.

## Paquets disponibles

La liste à jour, avec les versions de testing et de stable, est sur
[repos.arrera-software.fr](https://repos.arrera-software.fr).

| Paquet | Description | Type |
|---|---|---|
| `abpm` | Arrera Blue Package Manager (basé sur libdnf5) | natif |
| `blue-hub` | Blue Hub | natif |
| `arrera-wallpapers` | Fonds d'écran d'Arrera Blue | noarch |

Les autres paquets d'Arrera Blue arriveront au fil de la migration depuis COPR.

## Fonctionnement

```
meta.toml (commit Git figé)
   │
   ├─ x86_64  : compilé sur le serveur d'Arrera, dans un conteneur Fedora sans réseau
   └─ aarch64 : compilé sur une machine ARM de GitHub Actions
                 → le serveur vérifie l'attestation de provenance et
                   la concordance avec le x86_64 (mêmes sources, même SRPM)
   │
   ▼
signature (la clé ne quitte jamais le serveur) → testing → stable (après test)
```

- Chaque paquet est décrit dans `packages/<nom>/meta.toml` : dépôt Git source, **commit
  exact**, fichier `.spec`, et une catégorie d'affichage (`education` pour les logiciels
  éducatifs).
- La compilation a lieu dans des conteneurs Fedora jetables, sans accès au réseau.
- Le compte qui compile n'a pas accès à la clé de signature. La signature et la
  publication sont faites par un autre compte, sur le serveur d'Arrera.
- Un paquet déjà publié n'est jamais modifié : toute correction passe par une
  nouvelle `Release`.

## Contenu du dépôt Git

| Chemin | Rôle |
|---|---|
| `packages/<nom>/meta.toml` | description d'un paquet (source et commit à compiler) |
| `scripts/build-package.sh` | compilation (serveur et GitHub Actions) |
| `scripts/sign-publish.sh` | signature et publication dans `testing` |
| `scripts/repo-meta.sh` | métadonnées signées, publiées de façon atomique |
| `scripts/arrera-ops` | file d'attente, suivi de Git, publication, promotion, page web, conservation, alertes |
| `scripts/deploy.sh` | déploiement sur le serveur |
| `cli/arrera-repo` | outil du responsable (macOS et Linux) |
| `.github/workflows/build-aarch64.yml` | compilation aarch64 sur GitHub Actions |
| `docs/arrera-repo.md` | installation et utilisation de `arrera-repo` |
| `docs/automatisation.md` | fonctionnement de l'automatisation sur le serveur |
| `docs/cle-gpg.md` | création et gestion de la clé de signature |
| `docs/compilation-arm-github.md` | fonctionnement et sécurité de la compilation ARM sur GitHub |
| `docs/durees-compilation.md` | durées de compilation mesurées |

## Ajouter ou mettre à jour un paquet

1. Dans le dépôt du logiciel, mettez à jour le `.spec` (augmentez `Version` ou
   `Release`), puis poussez le commit.
2. Ici, créez ou modifiez `packages/<nom>/meta.toml` avec le **commit complet**
   (40 caractères) :

   ```toml
   [source]
   git    = "https://github.com/Arrera-Blue/<projet>.git"
   commit = "<empreinte complète du commit>"
   spec   = "<nom>.spec"
   mode   = "git-archive"

   [affichage]
   categorie = ""          # ou "education"
   ```

   Options de `[source]`, toutes facultatives :

   | Option | Usage |
   |---|---|
   | `archive = "<nom>"` | Nom de l'archive `Source0` (`<nom>-<version>.tar.gz`) quand ce n'est pas le `Name` du `.spec`. Exemple : les 4 `.spec` d'`arrera-branding` partagent l'archive `arrera-branding`. |
   | `subprojects = ["<dossier>", …]` | Dossiers ajoutés à l'archive : sous-module Git ou wrap Meson `wrap-git`. Chacun doit être figé par l'empreinte d'un commit (`revision` à 40 caractères dans le wrap) et venir d'une adresse HTTPS. Exemple : `["subprojects/gvc", "subprojects/libgxdp"]` pour les control-center. |

   Pour compiler un autre commit sur une version de Fedora, ajoutez une table
   `[source.f<version>]`, qui ne contient que `commit`. Les autres versions gardent le
   `commit` de `[source]` :

   ```toml
   [source.f46]
   commit = "<commit pour Fedora 46>"
   ```

   Seul un changement du commit lance une compilation, et seulement pour les versions
   concernées : changer `[source.f46]` ne recompile rien pour Fedora 44. Modifier
   seulement `[affichage]` ne recompile rien.

3. Ouvrez une pull request. Une fois fusionnée dans `main`, le serveur compile le
   paquet et le publie dans `testing`, en 5 minutes au plus et sans autre action.
   Le responsable peut aussi lancer une compilation avec
   [`arrera-repo`](docs/arrera-repo.md).
