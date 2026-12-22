# iOS icons

The default [Classic artwork](../iOS/Assets.xcassets/AppIcon.appiconset/AppIcon1024.png) is unchanged. The built-in imagegen tool produced two full-bleed color variants of the original. The catalog packages opaque 1024 × 1024 PNGs and small in-app previews. The viewer uses the system icon selection API.

## [Midnight](../iOS/Assets.xcassets/Midnight.appiconset/AppIcon1024.png)

```text
Use case: precise-object-edit, FastPort alternate icon Midnight. Use the attached original square 1024 by 1024 app icon. Preserve the exact silhouette and position of its two right-pointing chevrons and upright round-ended bar. Change only colors, material and light. Full bleed midnight ink navy, almost black at bottom left, subtly luminous petrol blue at top right. The mark is cool white with a very slight polished, beveled frosted-glass effect and a thin icy cyan edge highlight, retaining the sharp angular legibility at small sizes. Refined, quiet, uncluttered, dark-mode app icon. No text, no secondary elements, no rounded square outer border, no frame, no corner mask or transparency. Output one square full-bleed opaque raster icon at 1024×1024.
```

## [Sunrise](../iOS/Assets.xcassets/Sunrise.appiconset/AppIcon1024.png)

```text
Use case: precise-object-edit, FastPort alternate icon Sunrise. Use the attached original 1024 by 1024 square app icon. Keep its two angular right-pointing chevrons and upright round-ended bar in exactly the original silhouette, size and alignment. Change only color and lighting. Give the full-bleed background a radiant gradient from rich red-coral on the lower left to saturated tangerine with a hint of warm apricot light near the upper right. Keep the mark bright porcelain white, crisp, with very subtle enamel depth at the edges. High contrast, clean and legible at Home Screen sizes. No text, no sun or other objects, no border, no inset frame or rounded corners. Output one full-bleed opaque square icon at 1024×1024.
```

## Dark and tinted Classic

On iOS and iPadOS 18 or later, Home Screen customization can show Classic in a dark or tinted appearance. These two files are drawn from the same coordinates as the light icon. No image model is involved, so the output is repeatable:

```bash
swift Scripts/make-icon-appearances.swift
```

`AppIconDark1024.png` has a transparent background for the system’s dark backdrop. `AppIconTinted1024.png` is grayscale on black, and the system applies the chosen color. If the Classic artwork changes, update the coordinates in the script and run the `IconAppearance` offline test. It compares the size, position and shape of the mark in all three files. Midnight and Sunrise keep the system’s automatic treatment.
