#!/usr/bin/env python3
"""Wire tandoor-kitchen-units.js into the compiled IngredientsTable chunk.

    tandoor-kitchen-units.py <frontend-out-dir> <snippet.js>

Runs AFTER tandoor-inline-notes.py, whose appended note span it also covers.
Call sites are found by SHAPE (identifiers are renamed every release) and each
must match exactly once, so a reshaped component fails the build instead of
half-applying: a converted number beside an unconverted unit would be a wrong
recipe, which is worse than no feature.
"""
import pathlib
import re
import sys

if len(sys.argv) != 3:
    sys.exit(__doc__)
paths = list(pathlib.Path(sys.argv[1]).glob("assets/IngredientsTable-*.js"))
if len(paths) != 1:
    sys.exit(f"kitchen-units: expected 1 IngredientsTable asset, found {paths}")
src = paths[0].read_text(encoding="utf8")
if "hlKitchen" in src:
    sys.exit("kitchen-units: already patched")

ID = r"[A-Za-z_$][\w$]*"


def once(pattern: str, repl: str, text: str, what: str) -> str:
    found = len(re.findall(pattern, text))
    if found != 1:
        sys.exit(f"kitchen-units: expected 1 {what}, found {found}; component changed")
    return re.sub(pattern, repl, text)


# innerHTML:fmt(ing.amount,props.ingredientFactor,useFractions)
src = once(rf"(innerHTML:{ID}\({ID}\)\()({ID})\.amount,({ID}\.ingredientFactor),",
           r"\1hlKitchen.amount(\2,\3),1,", src, "amount cell")
# ing.unit&&!ing.noAmount&&ing.amount!=0?(...[text(str(unitName(ing,factor)),1)]
src = once(rf"(({ID})\.unit&&!\2\.noAmount&&\2\.amount!=0\?.{{0,60}}?{ID}\({ID}\()({ID}\({ID}\)\(\2,({ID}\.ingredientFactor)\))",
           r"\1hlKitchen.unit(\2,\4)||\3", src, "unit cell")
# our inline note:  ing.note?mk(`span`,null,`, `+str(ing.note),1)
factor = re.search(rf"hlKitchen\.unit\({ID},({ID}\.ingredientFactor)\)", src).group(1)
src = once(rf"(`, `\+{ID}\()({ID}\.note)\)",
           rf"\1hlKitchen.note(\2,{factor}))", src, "inline note")

snippet = pathlib.Path(sys.argv[2]).read_text(encoding="utf8")
# Imports are hoisted, so plain statements may precede them in a module.
paths[0].write_text(snippet + "\n" + src, encoding="utf8")
print(f"kitchen-units: patched {paths[0].name}")
