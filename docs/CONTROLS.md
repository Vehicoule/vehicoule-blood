> Deferred to M7–M8. Keep as design research. The Library prototype was rejected. See the [roadmap](ROADMAP.md).

# Material 3 Expressive controls for Library

These are sample frame dimensions from the imported Material 3 Design Kit. Fit the layout to available space and font scale. In particular, allow track titles and artist credits to wrap and keep the favorite target reachable.

| Blood control | Component set in FigCraft | Example variant | Frame |
| --- | --- | --- | --- |
| Media header | App bar | Small-centered, flat | 412 × 64 |
| Home, Explore, Library | Navigation Bar: Vertical items | Three destinations | 412 × 64 |
| Destination | Building Blocks/Navigation bars/Vertical nav item | Selected, pressed, large badge | 104 × 64 |
| Track row | List item | Middle-aligned, enabled, unselected | 280 × 80 |
| Favorite | Icon button | Square, medium, default width, enabled | 56 × 56 |
| Play | Button | Square, medium, enabled | 120 × 56 |
| Desktop navigation | Navigation Rail | Middle, three destinations | 96 × 800 |

Keep favorite state on the recording and focus on the playlist occurrence. Test enabled, pressed, hovered and keyboard-focused states independently of selection. Show a missing cover and an unavailable source in both themes. Use the same destinations in the compact bar and desktop rail.

## Inspect the reference

The kit stays outside Git. To inspect variants, run this from the checkout with a local FigCraft conversion at the path below. Change the component name to any set in the table.

```python
import json
from zipfile import ZipFile

with ZipFile(".blood/m22/M3E.figcraft") as kit:
    nodes = json.loads(kit.read("document.json"))["nodes"]
for node in nodes.values():
    if node.get("type") == "componentSet" and node.get("name") == "List item":
        for key in node["children"]:
            variant = nodes[str(key)]
            print(variant["name"], variant["width"], variant["height"])
```

FigCraft substituted Roboto for Google Sans and Google Sans Text on 18 layers and Inter for Google Symbols on one layer. Some strokes, bindings and prototype actions were lost. Check typography, icon shapes and interactions against the original before visual approval.
