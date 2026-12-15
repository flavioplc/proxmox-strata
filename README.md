# Proxmox VE — Strata LXC

Script de création d'un conteneur LXC **[Strata](https://github.com/Niko1221/Strata)** pour Proxmox VE, écrit sur le
modèle des [Proxmox VE Helper-Scripts](https://github.com/community-scripts/ProxmoxVE). Strata est un serveur LLM local
qui répartit les modèles MoE entre la VRAM et la RAM. La collection communautaire n'a pas de script pour lui.

Réglages par défaut pensés pour une **Tesla P4 (8 Go, Pascal)** avec 24 Go de RAM :

- Ubuntu 24.04, LXC **non privilégié**, 4 vCPU, 24 Go de RAM, 60 Go de disque
- GPU NVIDIA partagé avec l'hôte et les autres LXC (pas de passthrough PCIe)
- modèle **Qwen4-35B-A3B Compact**, contexte de 32k
- moteur CUDA 12 choisi automatiquement par Strata pour les cartes Pascal (support **expérimental**)
- modèle déchargé après 15 minutes sans requête, pour libérer la VRAM et la RAM
- service systemd `strata` lancé sous un utilisateur dédié, sans droits root
- API compatible OpenAI et Anthropic sur le port 8080, protégée par une clé

## Contenu

| Fichier | Rôle |
|---|---|
| `ct/strata.sh` | Exécuté sur l'hôte Proxmox : vérifie l'hôte, crée le LXC et gère les mises à jour |
| `install/strata-install.sh` | Exécuté dans le LXC : pilotes, Strata, moteur, configuration et service |

## Prérequis

- Proxmox VE 8.4 ou 9.x, processeur avec AVX2
- **Pilote NVIDIA 575.51 ou plus récent** chargé sur l'hôte. Pour une carte Pascal, prendre la série **580**, la
  dernière qui la prend en charge.
- 24 Go de RAM réellement disponibles et un stockage SSD

> **Avant de changer le pilote de l'hôte :** les LXC qui utilisent déjà le GPU (Jellyfin par exemple) doivent avoir
> des bibliothèques NVIDIA de la même version que l'hôte. Il faut donc les mettre à jour en même temps, sinon leur
> transcodage matériel s'arrête.

## Installation

Dans le shell de l'hôte Proxmox :

```bash
export COMMUNITY_SCRIPTS_URL=https://raw.githubusercontent.com/flavioplc/proxmox-strata/main
bash -c "$(curl -fsSL "$COMMUNITY_SCRIPTS_URL/ct/strata.sh")"
```

Le script vérifie le processeur, le pilote et la RAM disponible, puis demande la version du modèle, la taille du
contexte et la clé d'API (générée si le champ reste vide).

À la fin, le conteneur redémarre une fois, puis télécharge un second moteur (environ 1,3 Go) et le modèle (environ
27 Go). Pour suivre :

```bash
pct exec <CTID> -- journalctl -u strata -f
```

Afficher la clé d'API :

```bash
pct exec <CTID> -- grep ^API_KEY /etc/strata/strata.env
```

### Installation sans questions

| Variable | Défaut | Description |
|---|---|---|
| `var_strata_family` | `qwen4-35b-a3b` | Famille de modèle |
| `var_strata_model` | `compact` | Version du modèle |
| `var_strata_context` | `32k` | Taille du contexte |
| `var_strata_api_key` | générée | 16 caractères ou plus : lettres, chiffres, `.`, `_`, `-` |
| `var_strata_force` | `no` | `yes` : continuer même si l'hôte a moins de RAM disponible que demandé |
| `var_cpu` / `var_ram` / `var_disk` | `4` / `24576` / `60` | Ressources du conteneur |

## Utilisation

- Adresse pour Open WebUI ou OpenCode : `http://<IP>:8080/v1`, avec la clé d'API
- Configuration prête à copier pour OpenCode, dans le conteneur : `strata connect opencode`
- Moniteur en direct, dans le conteneur : `strata monitor`

Test rapide :

```bash
curl -H "Authorization: Bearer <clé>" http://<IP>:8080/v1/models
```

## Configuration

Les réglages sont dans `/etc/strata/strata.env`. Après une modification : `systemctl restart strata`.

Pour vérifier ce qu'un autre modèle demanderait, sans rien télécharger :

```bash
strata launch --plan --family qwen4-35b-a3b --model ud-iq4_xs --context 32k --vision off
```

### Déchargement automatique

Après 15 minutes sans requête, le modèle quitte la VRAM et la RAM. La requête suivante le recharge, ce qui prend
environ 20 secondes sur une P4. Pour changer ce délai, modifier la valeur (en secondes) dans `strata.env` :

```
EXTRA_ARGS=--set idle-unload=900
```

Laisser `EXTRA_ARGS=` vide pour garder le modèle chargé en permanence. Pour tout libérer immédiatement :
`systemctl stop strata`.

## Mesures sur une Tesla P4

Relevées le 15 décembre 2026 dans le moniteur de Strata : processeur 4 cœurs / 8 threads, PCIe Gen3 x16, Qwen4-35B-A3B
Compact, contexte de 32k, moteur 0.1.79. Ce sont quelques requêtes courtes, pas un banc d'essai complet.

| Mesure | Valeur |
|---|---|
| Génération | 19,1 à 20,3 tokens/s |
| Lecture du prompt (24 à 169 tokens) | 38 à 93 tokens/s |
| Experts trouvés en VRAM | 87 à 92 % |
| VRAM occupée | 7,5 Go sur 8 |
| Premier chargement du modèle | 21 s |
| Carte au repos, modèle chargé | 25 W, 74 °C |

La P4 n'a pas de ventilateur. Pendant une longue réponse, comparer sa température au seuil « Slowdown » :

```bash
nvidia-smi -q -d TEMPERATURE,PERFORMANCE
```

## Mise à jour

Relance les deux commandes d'installation, mais **depuis la console du conteneur** : le script passe alors en mode
mise à jour. Les modèles et les réglages sont conservés, et un moteur qui ne démarre pas n'est pas adopté.

Strata publie souvent de nouvelles versions : fais un snapshot du conteneur avant. Retour au moteur précédent :
`strata components rollback`.

## Limites

- **Validé sur une seule machine** (Proxmox VE et Tesla P4) : création du LXC, téléchargement, chargement et génération
  de texte. La mise à jour n'a été testée qu'en simulation, et la stabilité dans la durée reste à confirmer.
- **Pascal est expérimental dans Strata.** Un [plantage intermittent](https://github.com/Niko1221/Strata/issues/8210)
  est signalé sur GTX 1080 Ti avec ce modèle.
- **GPU partagé :** modèle chargé, Strata occupe presque toute la VRAM. Un transcodage Jellyfin simultané peut échouer
  ou ralentir (non testé). Le déchargement automatique limite le problème sans le supprimer.
- **Réseau :** l'API est en HTTP simple. Ne l'expose pas sur Internet : reste sur un VLAN interne ou passe par un VPN.
- **Pourquoi Ubuntu et pas Debian :** le dépôt NVIDIA pour Debian fournit un paquet `nvidia-smi` vide, or Strata s'en
  sert pour reconnaître la carte.

## Dépannage

| Symptôme | Vérification |
|---|---|
| « No engine matches this GPU » | `nvidia-smi` dans le conteneur ; même version de pilote que l'hôte |
| Le service redémarre en boucle | `journalctl -u strata -n 100` |
| L'hôte manque de RAM | réduire `CONTEXT`, ou arrêter le service quand il ne sert pas |

## Licence

MIT, comme les [Proxmox VE Helper-Scripts](https://github.com/community-scripts/ProxmoxVE) dont ce script reprend la
structure. Strata et les modèles ont leurs propres licences.
