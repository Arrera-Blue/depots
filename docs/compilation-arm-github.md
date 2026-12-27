# Compilation aarch64 sur GitHub Actions

## Pourquoi

Le VPS est en x86_64. Il compile l'aarch64 en émulant un processeur ARM avec QEMU,
16 à 23 fois plus lentement (voir `durees-compilation.md`). Pour les gros paquets comme
les control-center, il faudrait plusieurs heures.

Décision du responsable (27/12/2026) :
- **x86_64 :** compilé sur le VPS.
- **aarch64 :** compilé sur une machine ARM native de GitHub Actions, gratuite pour les
  dépôts publics.
- **QEMU :** reste sur le VPS comme secours.

**Écart assumé par rapport au cahier des charges**, qui prévoyait de tout compiler sur le
VPS : la compilation ARM dépend de GitHub. La signature, la publication et la clé GPG ne
sortent pas du VPS.

## Déroulement

1. `build-package.sh <paquet>` (compte `builder`, VPS) :
   1. Lit `meta.toml`.
   2. Fige l'image Fedora par son empreinte (`fedora@sha256:…`).
   3. Construit le SRPM et compile le x86_64 en local.
2. Si le paquet est natif, il lance le workflow `.github/workflows/build-aarch64.yml`
   sur `main`, avec l'identifiant de compilation, le paquet, la version de Fedora,
   l'image figée et le commit source.
3. Sur GitHub (`ubuntu-24.04-arm`), le workflow :
   1. Vérifie que le `meta.toml` de `main` pointe bien sur ce commit.
   2. Reconstruit le SRPM et compile sans réseau, dans le même conteneur Fedora.
   3. Produit une **attestation de provenance** signée (Sigstore) pour chaque RPM.
   4. Publie les RPM comme artefact, gardé 7 jours.
4. Le VPS attend la fin, télécharge l'artefact, puis vérifie, avant d'accepter quoi
   que ce soit :
   - l'attestation de chaque RPM : produite par `Arrera-Blue/depots/.github/workflows/build-aarch64.yml`,
     sur `refs/heads/main`, par une machine hébergée par GitHub (`--deny-self-hosted-runners`) ;
   - le `build.json` de GitHub : mêmes identifiant, paquet, version de Fedora, commit et image ;
   - le même nom, la même version et la même release pour les deux SRPM ;
   - les mêmes sources : le spec à l'octet près, les archives par leur contenu (noms,
     types, droits, données) ;
   - chaque RPM ARM provient du SRPM du VPS et est en `aarch64` (les `noarch` de GitHub
     sont écartés : on garde ceux du x86_64) ;
   - les mêmes sous-paquets natifs en x86_64 et en aarch64 ;
   - le champ Vendor `arrera` (contrôle commun à tous les RPM).
5. Le paquet n'arrive dans la zone d'attente qu'une fois tout vérifié ; `build.json`
   est écrit en dernier. `sign-publish.sh` ne change pas.

Si une étape échoue (GitHub indisponible, compilation en échec, attestation ou
concordance refusée), **rien n'est déposé, même pas le x86_64** : le cahier interdit de
publier une seule architecture en silence. Le script donne alors la commande de secours :

```bash
ARRERA_ARM=qemu build-package.sh <paquet> 44
```

Les noarch ne vont jamais sur GitHub.

## Sécurité du workflow

- **Déclenchement :** uniquement `workflow_dispatch`, jamais sur une pull request ou un fork.
- **Permissions :** aucune par défaut. La tâche a `contents: read`, ainsi que `id-token: write`
  et `attestations: write` pour l'attestation.
- **Actions :** seulement des actions officielles `actions/*`, figées par l'empreinte de
  leur commit.
- **Entrées :** passées au script par des variables d'environnement, jamais insérées dans
  la commande, et validées par `build-package.sh` (expressions régulières).
- **Pas de secret dans le dépôt GitHub :** le VPS utilise un jeton à granularité fine
  limité à `Arrera-Blue/depots`, avec seulement la permission Actions en lecture et en
  écriture. Il est rangé dans `/var/lib/arrera/builder/.github-token` (mode 600, compte
  `builder`). `gh` tourne dans un conteneur Fedora (`localhost/arrera-gh-tools:f44`,
  reconstruit tous les 7 jours), et le jeton lui passe par une variable d'environnement,
  jamais par la ligne de commande.
- **Point de confiance :** quiconque peut pousser sur `main` de `Arrera-Blue/depots` peut
  modifier ce workflow. Une règle de protection de `main` (relecture obligatoire) est
  recommandée.

## Limites connues

- **Dépendances :** les deux compilations installent leurs dépendances depuis les miroirs
  Fedora à quelques minutes d'intervalle. Si une mise à jour Fedora tombe entre les deux,
  les bibliothèques de compilation peuvent différer d'une version mineure. L'image de
  base est, elle, identique.
- **Jeton :** un jeton à granularité fine expire. Il faut le renouveler avant la date
  choisie à sa création.
- **Durée :** une compilation GitHub est limitée à 6 h, et le VPS attend au plus 7 h.

## Tests effectués (27/12/2026)

| Test | Résultat |
|---|---|
| Mode `--ci` simulé sur le VPS (QEMU) avec abpm | RPM aarch64, SRPM, `build.json`, journaux produits |
| Vérification côté VPS de ce résultat | acceptée : sources identiques, même SRPM, mêmes sous-paquets |
| RPM x86_64 glissé parmi les RPM ARM | refusé (« architecture inattendue »), zone d'attente vide |
| Commit différent dans le `build.json` GitHub | refusé, zone d'attente vide |
| Archive source recompressée, même contenu | acceptée |
| Contenu de l'archive modifié / spec modifié | refusés |
| `gh` de Fedora 44 : options `--signer-workflow`, `--source-ref`, `--deny-self-hosted-runners` | présentes |

Non testé avant la mise en ligne du workflow : l'exécution réelle sur GitHub,
l'attestation, le téléchargement de l'artefact et les droits du jeton.
