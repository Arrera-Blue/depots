# Clé GPG du dépôt Arrera : création et installation

**À faire par le responsable uniquement.** Aucun agent ne crée, n'exporte ni ne lit la
clé privée (règle de sécurité du projet).

## Principe

| Élément | Où il vit | Rôle |
|---|---|---|
| Clé principale (certification) | **hors ligne**, sur 2 clés USB | identité du dépôt ; sert seulement à créer, prolonger ou révoquer des sous-clés |
| Certificat de révocation | avec la clé principale, + une copie papier ou ailleurs | annuler la clé si elle est perdue ou volée |
| Sous-clé de signature, **sans phrase secrète** | VPS, compte `signer` uniquement | signe les RPM et les métadonnées |
| Clé publique `RPM-GPG-KEY-arrera` | dépôt publié, paquet `arrera-release` | vérification par les machines |

Si le VPS est compromis, on révoque la sous-clé et on en crée une nouvelle :
l'identité du dépôt (clé principale) ne change pas.

## 0. Sur Mac (macOS)

Un Linux n'est pas nécessaire. Préparation :

```bash
brew install gnupg
```

La phrase secrète sera demandée directement dans le Terminal.

Différences avec les commandes Linux ci-dessous :

- **Formate la clé USB en APFS (chiffré)** avec Utilitaire de disque. Pas d'exFAT ni de
  FAT32 : GnuPG doit créer des fichiers spéciaux (sockets) dans son dossier, ce que ces
  formats ne permettent pas. Le chiffrement protège en plus la clé si la clé USB est perdue.
- Le chemin de la clé USB est `/Volumes/<NOM_DE_LA_CLE>` (et non `/run/media/...`).
- `shred` n'existe pas sur macOS : utilise `rm` à la place.
- N'enregistre jamais la phrase secrète de la clé principale dans le trousseau macOS.

## 1. Sur ton PC : créer la clé

Branche une clé USB et garde tout le trousseau dessus (jamais dans `~/.gnupg`).

```bash
export GNUPGHOME=/run/media/$USER/<CLE_USB>/arrera-gpg   # Mac : /Volumes/<CLE_USB>/arrera-gpg
mkdir -p "$GNUPGHOME" && chmod 700 "$GNUPGHOME"

# Clé principale : certification seulement. Choisis une phrase secrète forte.
gpg --quick-generate-key "Arrera Blue Repository <blue@arrera-software.fr>" rsa4096 cert 10y

FPR=$(gpg --list-keys --with-colons blue@arrera-software.fr | awk -F: '/^fpr/{print $10; exit}')
echo "Empreinte : $FPR"      # à me donner : ce n'est pas un secret

# Sous-clé de signature, valable 3 ans (prolongeable avec la clé principale)
gpg --quick-add-key "$FPR" rsa4096 sign 3y

# Certificat de révocation (créé automatiquement) : vérifie qu'il est là
ls "$GNUPGHOME/openpgp-revocs.d/"

# Clé publique
gpg --armor --export "$FPR" > RPM-GPG-KEY-arrera
```

## 2. Sur ton PC : exporter la sous-clé pour le VPS, sans phrase secrète

```bash
T=$(mktemp -d) && chmod 700 "$T"
gpg --armor --export-secret-subkeys "$FPR" > "$T/sub.asc"     # demande la phrase secrète
gpg --homedir "$T" --import "$T/sub.asc"
gpg --homedir "$T" --passwd "$FPR"      # ancienne phrase, puis laisser VIDE et confirmer
gpg --homedir "$T" --armor --export-secret-subkeys "$FPR" > arrera-signing-subkey.asc
gpgconf --homedir "$T" --kill gpg-agent; rm -rf "$T"
```

## 3. Copier vers le VPS (par Tailscale)

```bash
scp arrera-signing-subkey.asc RPM-GPG-KEY-arrera almalinux@100.106.251.55:/tmp/
shred -u arrera-signing-subkey.asc      # ne garder aucune copie sur le PC (Mac : rm)
```

## 4. Sur le VPS : installer la sous-clé dans le compte `signer`

Remplace `<EMPREINTE>` par la valeur de `$FPR`.

```bash
sudo install -o signer -g signer -m 600 /tmp/arrera-signing-subkey.asc /var/lib/arrera/signer/
shred -u /tmp/arrera-signing-subkey.asc
cd / && sudo -u signer gpg --batch --import /var/lib/arrera/signer/arrera-signing-subkey.asc
sudo -u signer shred -u /var/lib/arrera/signer/arrera-signing-subkey.asc
echo "KEY_FPR=<EMPREINTE>" | sudo -u signer tee /var/lib/arrera/signer/signing.conf
sudo -u signer gpg -K      # doit afficher "sec#" (principale ABSENTE) et "ssb" (sous-clé)
```

`sec#` confirme que la clé principale n'est pas sur le VPS.

## 5. Sauvegardes hors ligne

- Copie le dossier `arrera-gpg` de la clé USB sur **une deuxième clé USB**, rangée ailleurs.
- Imprime ou recopie le certificat de révocation (`openpgp-revocs.d/<EMPREINTE>.rev`).
- Note la phrase secrète de la clé principale dans ton gestionnaire de mots de passe.

## Opérations futures (toujours par le responsable)

- **Prolonger la sous-clé** avant expiration : `gpg --quick-set-expire <EMPREINTE> 3y '*'`
  avec la clé USB, puis republier la clé publique (dépôt + `arrera-release`).
- **Révoquer la sous-clé** (VPS compromis) : `gpg --edit-key <EMPREINTE>`, `key 1`,
  `revkey`, puis créer une nouvelle sous-clé et refaire les étapes 2 à 4.
