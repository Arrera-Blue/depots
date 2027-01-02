# arrera-repo : l'outil du responsable

`arrera-repo` envoie les demandes au VPS par SSH, à travers Tailscale ; le VPS fait tout
le travail. Une compilation continue sur le VPS même si le poste est éteint ou déconnecté.

Il fonctionne sur macOS et sur Linux, avec seulement `bash`, `ssh` et `tar`.

## Installation

### 1. Créer les deux clés SSH (une fois par poste)

Chaque poste (Mac, PC, VM…) a ses propres clés : on peut ainsi retirer un poste perdu
sans toucher aux autres.

```bash
ssh-keygen -t ed25519 -f ~/.ssh/arrera-build   -C "arrera-repo build"
ssh-keygen -t ed25519 -f ~/.ssh/arrera-promote -C "arrera-repo promote"
```

Mettez une phrase de passe, au moins sur la clé de promotion, car c'est elle qui publie
dans stable. Sur macOS, `ssh-add --apple-use-keychain ~/.ssh/arrera-build` évite de la
retaper. Un poste qui n'a pas à promouvoir (une VM de compilation, par exemple) n'a
besoin que de la clé `arrera-build`.

Envoyez ensuite les **clés publiques** (`~/.ssh/arrera-build.pub` et
`~/.ssh/arrera-promote.pub`) à l'administrateur du VPS, avec le nom du poste. Il les
installe avec :

```bash
sudo scripts/deploy.sh --add-key build   mac arrera-build.pub
sudo scripts/deploy.sh --add-key promote mac arrera-promote.pub
sudo scripts/deploy.sh --list-keys                 # postes autorisés
sudo scripts/deploy.sh --remove-key build mac      # retirer un poste
```

Les clés privées ne quittent jamais le poste. Le VPS refuse qu'une même clé serve aux
deux rôles.

### 2. Installer l'outil

```bash
mkdir -p ~/.local/bin ~/.config/arrera-repo
curl -fsSL https://raw.githubusercontent.com/Arrera-Blue/depots/main/cli/arrera-repo -o ~/.local/bin/arrera-repo
chmod +x ~/.local/bin/arrera-repo
cat > ~/.config/arrera-repo/config <<'EOF'
HOST=<adresse Tailscale du VPS>
BUILD_KEY=~/.ssh/arrera-build
PROMOTE_KEY=~/.ssh/arrera-promote
EOF
```

Sur macOS, ajoutez `~/.local/bin` à votre `PATH` si besoin, par exemple dans `~/.zshrc` :
`export PATH="$HOME/.local/bin:$PATH"`.

Au premier lancement, ssh demande de confirmer l'empreinte du serveur.

## Utilisation

| Commande | Effet |
|---|---|
| `arrera-repo build --git <paquet>` | compile la version décrite dans `packages/<paquet>/meta.toml` |
| `arrera-repo build <dossier>` | compile un dossier local (un `.spec` à la racine, plus les sources) |
| `arrera-repo build <fichier.src.rpm>` | compile un SRPM |
| `arrera-repo status [id]` | état de la file, ou d'une compilation par architecture |
| `arrera-repo logs <id> [--follow] [--arch aarch64]` | journal, en direct avec `--follow` |
| `arrera-repo cancel <id>` | annule une compilation en attente ou en cours |
| `arrera-repo list [--stable]` | paquets publiés |
| `arrera-repo promote <paquet>` | passe la dernière version de testing à stable, après confirmation |

Options de `build` :
- `--release <N>` : version de Fedora (44 par défaut) ;
- `--nowait` : rend la main tout de suite ;
- `--arm qemu` : secours, aarch64 émulé sur le VPS au lieu de GitHub.

`build` affiche l'identifiant, puis suit la compilation jusqu'à la publication dans
**testing**. Le code de sortie vaut 0 si le paquet est publié, et autre chose sinon.

### Règles

- **Tout passe par testing.** Rien n'arrive dans stable sans `promote`.
- **`promote` refuse :**
  - un paquet compilé depuis un dossier local ou un SRPM : seul ce qui vient de Git va
    dans stable, pour que tout paquet stable puisse être recompilé ;
  - un paquet sans aarch64, sauf si son `.spec` le limite avec `ExclusiveArch`.
- **Un paquet natif n'est jamais publié pour une seule architecture.** Pour livrer en
  x86_64 seulement, mettez `ExclusiveArch: x86_64` dans le `.spec`.
- **Une version déjà publiée n'est jamais remplacée :** augmentez `Release`.
- **La clé de compilation** ne permet ni `promote` ni l'ouverture d'un terminal. Les deux
  clés ne sont acceptées que depuis Tailscale.

## Sans arrera-repo : par Git

Un commit sur `main` qui change le commit d'un `packages/<paquet>/meta.toml` lance la
compilation tout seul (seulement pour les versions de Fedora concernées), en 5 minutes
au plus, puis publie dans testing. Si plusieurs paquets changent dans le même commit, ils
sont compilés dans l'ordre de leurs dépendances de compilation.
