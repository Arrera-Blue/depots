# Automatisation du dépôt (phase 4)

## Vue d'ensemble

```
arrera-repo (Mac/Linux) ──SSH via Tailscale──► arrera-build    ─► file d'attente
                                            └─► arrera-promote ─► sudo -u signer promote
commit sur main (meta.toml) ──► arrera-sync (builder, 5 min) ─► file d'attente

file d'attente ─► arrera-worker (builder) ─► build-package.sh ─► staging
staging ─► arrera-publisher (signer, chaque minute) ─► signature ─► testing ─► page web
```

## Comptes

| Compte | Rôle | Accès |
|---|---|---|
| `builder` | compile (worker, sync, nettoyage local, disque) | file d'attente, staging, journaux, cache ; ni la clé GPG, ni le dépôt publié |
| `signer` | signe, publie, promeut, purge, génère la page | clé GPG, dépôt publié ; lecture seule du reste |
| `arrera-build` | SSH : build, upload, status, logs, cancel, list | écriture dans la file (groupe `arrera-q`), lecture des journaux (ACL) |
| `arrera-promote` | SSH : promote, list | `sudo -u signer arrera-ops promote` seulement |

Les deux comptes SSH ont deux verrous :
- **leur shell de connexion** est `arrera-ssh-gate`, qui ne lance que le serveur
  `arrera-ops server <rôle>` ;
- **leur `authorized_keys`**, qui appartient à root, impose
  `restrict,from="<plages Tailscale>",command=...`.

Sans terminal, sans redirection, et seulement depuis Tailscale. `sshd_config` n'est pas
modifié.

## Fichiers sur le VPS

| Chemin | Contenu |
|---|---|
| `/usr/local/libexec/arrera/` | scripts (root, déployés par `scripts/deploy.sh`, jamais automatiquement) |
| `/etc/arrera/arrera.conf` | configuration (version par défaut, alertes, conservation) |
| `/srv/arrera/queue/` | demandes (`incoming/`), envois (`uploads/`), annulations (`cancel/`) |
| `/srv/arrera/state/builds/` | état des compilations (builder) |
| `/srv/arrera/state/published/`, `stable/` | traces de publication (signer) : fichiers, origine, commit |
| `/srv/arrera/state/publish-failed/` | publications refusées, avec la raison |
| `/srv/arrera/git/depots/` | clone de `depots`, tenu à jour par `arrera-sync` (seuls les `meta.toml` y sont lus) |
| `/srv/arrera/repo/index.html` | page web, régénérée à chaque publication |

## Services systemd

| Unité | Compte | Fréquence |
|---|---|---|
| `arrera-worker.service` | builder | en continu |
| `arrera-sync.timer` | builder | toutes les 5 minutes |
| `arrera-publisher.timer` | signer | chaque minute |
| `arrera-purge-local.timer` | builder | chaque jour à 4 h 10 |
| `arrera-purge-repo.timer` | signer | chaque jour à 4 h 40 |
| `arrera-diskcheck.timer` | builder | toutes les heures |

Journaux : `journalctl -u 'arrera-*'`.

## Publication atomique

Dans chaque dépôt (`x86_64`, `aarch64`, `source`, `debug/<arch>`), `repodata` est un lien
symbolique vers `.meta/<horodatage>/`. `repo-meta.sh` :
1. écrit un nouveau jeu complet de métadonnées ;
2. y ajoute des liens vers les fichiers du jeu précédent ;
3. remplace le lien par un seul `rename()`.

Un client voit l'ancien jeu complet ou le nouveau, jamais un mélange. S'il a lu l'ancien
`repomd.xml` juste avant la bascule, il trouve encore les fichiers que celui-ci annonce.

Les RPM sont copiés avant la bascule, et un RPM retiré n'est supprimé que 2 jours après
avoir quitté les métadonnées.

## Paquets de débogage

Les paquets `-debuginfo` et `-debugsource` sont publiés à part, dans
`<canal>/<version>/debug/<arch>/` :

```
[arrera-testing-debug]
baseurl=https://repos.arrera-software.fr/testing/$releasever/debug/$basearch/
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://repos.arrera-software.fr/RPM-GPG-KEY-arrera
```

## Dépendances entre paquets Arrera

Les conteneurs de compilation activent le dépôt testing d'Arrera, avec signatures
vérifiées : un paquet peut dépendre, à la compilation, d'un autre paquet Arrera déjà
publié.

`arrera-sync` compile un paquet pour chaque version de Fedora de `releases` dont le
commit a changé : celui de `[source.f<version>]` s'il existe, sinon celui de `[source]`.
Une modification qui ne touche pas au commit (catégorie, commentaire) ne compile rien.
Ajouter une version à `releases` ne recompile pas les paquets existants : lancez-les avec
`arrera-repo build --git <paquet> --release <version>`.

Quand un commit modifie plusieurs paquets, `arrera-sync` lit les `BuildRequires` de leurs
`.spec` (au commit de cette version) et les compile dans l'ordre. Un paquet attend que ses
dépendances soient **publiées** dans testing, et échoue si l'une d'elles échoue.

## Conservation

Réglages dans `/etc/arrera/arrera.conf` :

| Élément | Règle |
|---|---|
| testing | la dernière version de chaque paquet reste ; les plus anciennes partent après `testing_days` (30) |
| stable | les `stable_keep` (3) dernières versions de chaque paquet |
| journaux | `logs_days` (90) |
| zone d'attente | effacée 1 h après publication, ou 7 jours après un refus |
| images Podman de compilation | effacées après 1 jour |

**`purge_apply = false`** : la purge des paquets est en simulation. Elle envoie un e-mail
listant ce qu'elle supprimerait, sans rien supprimer. La passer à `true` demande l'accord
du responsable.

## Alertes

Les alertes sont des e-mails envoyés à `mail_to` par le serveur mail du VPS, depuis le
compte d'envoi `depot@arrera-software.fr` : port 587, STARTTLS avec certificat vérifié,
authentification. Le serveur ne relaie vers l'extérieur (Gmail…) que les envois
authentifiés, qui sont aussi signés DKIM. Le mot de passe du compte est dans
`/etc/arrera/smtp-pass` (640 root:arrera-mail : lisible par builder et signer, pas par les
comptes SSH). `sudo -u builder /usr/local/libexec/arrera/arrera-ops test-mail` envoie une
alerte de test.

Elles signalent :
- une compilation en échec ;
- une publication refusée ;
- un `meta.toml` illisible ;
- des dépendances circulaires ;
- un disque utilisé au-delà de `disk_alert_percent` (au plus une alerte par jour) ;
- la liste des paquets que la purge supprimerait.

## Déployer une modification des scripts

```bash
cd /chemin/vers/une/copie/relue/de/depots
sudo scripts/deploy.sh
sudo systemctl restart arrera-worker      # seulement si aucune compilation n'est en cours
```

`deploy.sh` utilise `install`, qui crée un nouveau fichier : un script en cours
d'exécution n'est jamais modifié sous ses pieds.

## Tester sans toucher au dépôt publié

`ARRERA_ROOT=<dossier>` fait travailler `arrera-ops` sur une copie : dépôt, états,
zone d'attente. C'est ainsi que `promote` a été testé, sans toucher au vrai stable.
