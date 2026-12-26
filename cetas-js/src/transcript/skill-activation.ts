/**
 * Recognise persisted skill-activation messages.
 *
 * Two wire shapes reach disk as role:"user":
 *   - the harness envelope injected for `$name` mentions
 *     (`<posoco-context type="skill_activation" source="skill:NAME" …>`)
 *   - the legacy terminal prompt (`<activated-skill name="NAME">…`) written by
 *     `$name` submissions before the core hook took over.
 * Both are machine context, never user speech: callers project the skill name
 * as an activation row instead of echoing the instructions.
 */

export interface SkillActivationEvent {
  name: string;
  /** Failure text for `skill_activation_error`; absent on success. */
  error?: string;
}

export interface SkillActivationParse {
  activations: SkillActivationEvent[];
  /** User tail carried by a legacy `<activated-skill>` prompt, if any. */
  residualUserText: string;
}

const CONTEXT_ENVELOPE =
  /<(posoco|cetas)-context\b([^>]*)>([\s\S]*?)<\/\1-context>/g;
const HOST_ENVELOPE = /<activated-skill\b[^>]*\bname="([^"]*)"[^>]*>[\s\S]*?<\/activated-skill>/g;
const HOST_DEFAULT_TAIL = "Follow the activated skill's instructions.";

function attr(attrs: string, name: string): string | undefined {
  const match = new RegExp(`(?:^|\\s)${name}="([^"]*)"`).exec(attrs);
  return match?.[1];
}

function unescapeXml(text: string): string {
  return text
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&amp;/g, "&");
}

function contextActivations(text: string): SkillActivationEvent[] {
  const activations: SkillActivationEvent[] = [];
  for (const match of text.matchAll(CONTEXT_ENVELOPE)) {
    const attrs = match[2] ?? "";
    const type = attr(attrs, "type");
    if (type !== "skill_activation" && type !== "skill_activation_error") {
      continue;
    }
    const source = attr(attrs, "source") ?? "";
    const name = source.startsWith("skill:")
      ? source.slice("skill:".length)
      : attr(attrs, "name") ?? "";
    if (name.length === 0) continue;
    if (type === "skill_activation_error") {
      activations.push({ name, error: unescapeXml((match[3] ?? "").trim()) });
    } else {
      activations.push({ name });
    }
  }
  return activations;
}

function hostActivations(text: string): SkillActivationEvent[] {
  const activations: SkillActivationEvent[] = [];
  for (const match of text.matchAll(HOST_ENVELOPE)) {
    const name = match[1] ?? "";
    if (name.length > 0) activations.push({ name });
  }
  return activations;
}

export function parseSkillActivationText(
  text: string,
): SkillActivationParse | undefined {
  const activations = contextActivations(text);
  if (activations.length > 0) {
    return { activations, residualUserText: "" };
  }
  const host = hostActivations(text);
  if (host.length === 0) return undefined;
  let lastEnd = 0;
  for (const match of text.matchAll(HOST_ENVELOPE)) {
    lastEnd = (match.index ?? 0) + match[0].length;
  }
  const tail = text.slice(lastEnd).trim();
  const lastName = host[host.length - 1]!.name;
  const residualUserText =
    tail.length > 0 && tail !== HOST_DEFAULT_TAIL
      ? `$${lastName} ${tail}`
      : "";
  return { activations: host, residualUserText };
}
