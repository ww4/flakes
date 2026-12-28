/* Homelab patch: scaled amounts in the measure you would reach for, and
 * scalable numbers inside ingredient notes. Prepended to the compiled
 * IngredientsTable chunk by tandoor-kitchen-units.py; tested by
 * tandoor-kitchen-units.test.js. */
var hlKitchen = (function () {
  var TSP = { tsp: 1, teaspoon: 1, teaspoons: 1, tbsp: 3, tablespoon: 3, tablespoons: 3, cup: 48, cups: 48 };

  /* Is n a whole number of `step`s? Amounts are stored rounded, hence slack. */
  function whole(n, step) {
    return Math.abs(n / step - Math.round(n / step)) * step < 0.005;
  }

  /* [amount, unit] when the scaled amount is exactly one kitchen measure,
   * otherwise null: 4 tbsp is 1/4 cup, but 6 tbsp stays 6 tbsp, because
   * 1/4 cup + 2 tbsp dirties two measures to save nothing.
   * Unscaled amounts are left exactly as the recipe was written. */
  function convert(amount, factor, unit) {
    var per = TSP[String(unit || "").trim().toLowerCase()];
    if (!per || !(amount > 0) || !(factor > 0) || Math.abs(factor - 1) < 1e-6) return null;
    var t = amount * factor * per;
    var cup = whole(t, 12) || whole(t, 16);          /* quarters or thirds of a cup */
    if (per === 48) {
      return !cup && t < 48 && whole(t, 3) ? [Math.round(t / 3), "tbsp"] : null;
    }
    if (cup && t > 11.9) {
      var c = whole(t, 12) ? Math.round(t / 12) / 4 : Math.round(t / 16) / 3;
      return [c, c > 1 ? "cups" : "cup"];
    }
    if (per === 1) return whole(t, 3) ? [Math.round(t / 3), "tbsp"] : null;
    return t < 2.99 && whole(t, 0.25) ? [Math.round(t * 4) / 4, "tsp"] : null;
  }

  function unitName(ing) { return ing.unit && ing.unit.name; }

  function amount(ing, factor) {
    var c = convert(ing.amount, factor, unitName(ing));
    return c ? c[0] : ing.amount * factor;
  }

  function unit(ing, factor) {
    var c = convert(ing.amount, factor, unitName(ing));
    return c ? c[1] : null;
  }

  /* 2.25 -> "2 1/4". Notes are plain text, so no <sup> markup here. */
  function text(n) {
    var base = Math.floor(n + 0.005), rest = n - base, dens = [2, 3, 4, 8, 16];
    if (rest < 0.005) return String(base);
    for (var i = 0; i < dens.length; i++) {
      var num = Math.round(rest * dens[i]);
      if (Math.abs(rest - num / dens[i]) < 0.004) return (base ? base + " " : "") + num + "/" + dens[i];
    }
    return String(Math.round(n * 100) / 100);
  }

  /* Only numbers marked {{ scale(2) }} change: the same tag Tandoor itself
   * uses in step text. "15 oz can" and "cut 1 inch thick" must not scale,
   * and nothing but the author can tell those apart. */
  var TAG = /\{\{\s*scale\(\s*([0-9]*\.?[0-9]+)\s*\)\s*\}\}(?:(\s+)(tsp|tbsp|cups?)\b)?/g;
  function note(s, factor) {
    return String(s).replace(TAG, function (_, n, gap, u) {
      var c = u ? convert(+n, factor, u) : null;
      if (c) return text(c[0]) + gap + c[1];
      return text(n * factor) + (u ? gap + u : "");
    });
  }

  return { convert: convert, amount: amount, unit: unit, note: note };
})();
