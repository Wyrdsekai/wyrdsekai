// Ward Room furnishing — grant stone ("hermod-grant-stone" RoomObject,
// display name "grant stone" → normalized linkage "grant_stone").
// Collision-checked: the Study's "privacy ward stone" is the CONSENT
// system (world.grants); this stone is the HERMOD system — what the
// household's Hermod 0.4.0 daemon currently lets this Wyrdsekai program
// use in the house, and a way for the steward to propose ending a grant.
//
// Reads through world.hermod.grants(); stop proposals through
// world.hermod.revoke(id) — steward only, enforced provider-side.
// Hermod enforces "a program proposes, a person decides": a proposal
// still waits for a person to sign it via `hermod proposals` or phone.
exports.manifest = {
  name: "grant_stone",
  version: "1.0.0",
  description: "A rune-cut stone that shows what the house's Hermod pool lets this node use — and lets the steward propose ending a grant.",
  author: "did:wyrd:system",
  capabilities: ["hermod.grant.revoke"],
  embodiment: {
    silent: false,
    emits: ["body_language"],
    descriptor_template: "{actor} rests a hand on the grant stone; the runes rearrange themselves into an accounting."
  },
  commands: [
    { label: "Read the Hermod house grants", args: "" },
    { label: "Propose stopping a grant", args: "revoke <grantId>" },
    { label: "Grant stone help", args: "help" }
  ]
};

function usageFooter() {
  return [
    "",
    "Commands:",
    "  use grant stone              — what the house's Hermod pool lets this node use",
    "  use grant stone revoke <id>  — propose ending a grant (steward only; confirmed in Hermod)",
    "  use grant stone help         — this help",
    "Connect or inspect at the node: wyrd hermod status | grants | models | proposals.",
    "New grants are signed by a person in Hermod (`hermod allow ...`)."
  ].join("\n");
}

function renderGrants() {
  var rows;
  try { rows = world.hermod.grants(); } catch (e) { rows = null; }
  if (!rows || rows.length === 0) {
    return "The stone's runes lie dormant — this node holds no Hermod grants (or Hermod is not connected)."
      + usageFooter();
  }
  if (rows.length === 1 && rows[0].status === "unavailable") {
    return "The stone is silent — Hermod did not answer: " + (rows[0].error || "unreachable") + "."
      + usageFooter();
  }
  var lines = ["The grant stone's runes read:"];
  for (var i = 0; i < rows.length; i++) {
    var g = rows[i];
    if (g.text) {
      lines.push("  " + (g.grantId ? g.grantId + "  " : "") + g.text);
    } else if (g.grantId) {
      lines.push("  [" + (g.status || "active") + "] " + g.grantId);
    }
  }
  return lines.join("\n") + usageFooter();
}

function revoke(args) {
  var target = args.replace(/^revoke\s+/i, "").trim();
  if (!target) {
    return "Propose ending which grant? Name the 8-character id shown by `use grant stone`." + usageFooter();
  }
  var result;
  try { result = world.hermod.revoke(target); } catch (e) {
    return "The stone shudders: " + e.message;
  }
  if (!result || result.ok !== true) {
    var reason = result && result.error ? result.error : "the stone does not answer";
    return "The runes refuse: " + reason + ".";
  }
  var num = result.proposalNumber ? " (proposal #" + result.proposalNumber + ")" : "";
  return "A proposal to end grant " + target + num + " has been placed before the house. "
    + (result.note ? result.note + "." : "");
}

exports.invoke = function (params) {
  var args = (params && (params.args || params.text) || "").trim();
  if (!args) return { summary: renderGrants() };
  if (/^help$/i.test(args)) return { summary: "The grant stone hums." + usageFooter() };
  if (/^revoke\b/i.test(args)) return { summary: revoke(args) };
  return { summary: "The stone does not know that rune (\"" + args + "\")." + usageFooter() };
};
