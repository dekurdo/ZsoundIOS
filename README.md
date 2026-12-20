# Zsound iOS

Lecteur musical natif iOS (SwiftUI + AVPlayer) — interface **Zsound Bleu** & **Noir pur OLED**, barre Liquid Glass, algorithme ZS type Spotify (*Découvertes de la semaine*, *En boucle*, *Mix du moment*, *ZS Mix*), paroles synchronisées et qualité audio adaptative.

## Installation & Mises à jour automatiques (AltStore)

Ajoute la source officielle directement dans **AltStore → Browse → Sources → `+`** :

```text
https://raw.githubusercontent.com/dekurdo/ZsoundIOS/main/source.json
```

Ou télécharge le dernier `.ipa` directement (Sideloadly / AltStore) :

- **Dernière release (.ipa)** : https://github.com/dekurdo/ZsoundIOS/releases/latest/download/Zsound.ipa

## Compilation automatique

Chaque push sur `main` vérifie les parseurs et l'algorithme (`ios/check/main.swift`), compile l'app avec le SDK iOS 27 (iOS 26 minimum, Liquid Glass natif sans repli), publie `Zsound.ipa` dans les Releases GitHub et met à jour `source.json`.
