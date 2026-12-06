# Khua App Icon

This directory holds the canonical source for the Khua app icon, kept separate from `Apps/Mac/Resources` so artwork updates stay explicit.

Icon Composer (`KhuaPlayer.icon`) applies an unavoidable platform shell and white rim in compiled output; the shipping target therefore uses the static `AppIcon.appiconset` exported from `KhuaPlayer-StaticMaster-1024.png`.

Make normal visual edits directly in `KhuaPlayer.icon`. Run `prepare_icon_composer_layers.py` only when the flattened master changes and layers must be reconstructed.

## Export and verify

From this directory:

```sh
python3 -m pip install -r requirements.txt
python3 export_static_appicon.py
python3 export_static_appicon.py --check
python3 check_appicon.py
```

Update the Xcode target from the repository root after exporting:

```sh
python3 Design/AppIcon/export_static_appicon.py \
  --output Apps/Mac/Resources/Assets.xcassets/AppIcon.appiconset
```
