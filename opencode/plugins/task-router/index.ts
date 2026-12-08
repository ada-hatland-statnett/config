import { Plugin } from "@opencode/plugin"

const providerID = "github-copilot"
const flash = "mai-code-2-flash"
const routes = {
  quick: { providerID, id: flash, variant: "low" },
  standard: { providerID, id: "gpt-6.2-astra", variant: "medium" },
  deep: { providerID, id: "gpt-6.2-astra", variant: "high" },
}

// A single-layer text classifier. Fit the word weights once when the plugin loads.
const examples = {
  quick: [
    "hi hello hey", "simple test", "ping", "say hello", "reply with one word", "return exactly this text",
    "fix a typo", "correct the spelling", "rename this variable", "format the file", "sort the imports",
    "list the files", "where is the config", "what is the version", "print the current directory",
  ],
  standard: [
    "write unit tests", "add a test case", "implement a feature", "build a parser", "add a config option",
    "fix this bug", "refactor the function", "update the documentation", "explain this code", "review my changes",
    "handle missing input", "add validation", "change the settings", "summarize the attached file",
  ],
  deep: [
    "debug an intermittent failure", "diagnose a deadlock", "fix a race condition", "analyze a concurrency bug",
    "design a distributed system", "evaluate architecture tradeoffs", "design a zero downtime migration",
    "investigate memory corruption", "prove the correctness invariant", "recover from partial failover",
    "audit authentication security", "trace a production regression", "diagnose duplicate commits under load",
  ],
} satisfies Record<keyof typeof routes, string[]>

const labels = ["quick", "standard", "deep"] as const
const stopWords = new Set("a an the this is to in of from it my with please".split(" "))
function features(text: string) {
  const words = (text.slice(0, 8000).toLowerCase().match(/[a-z0-9]+/g) ?? []).filter(word => !stopWords.has(word))
  return new Set([...words, ...words.slice(1).map((word, i) => `${words[i]} ${word}`)])
}

const weights = new Map<string, number[]>()
function scores(input: Set<string>) {
  return labels.map((_, i) => {
    let score = 0
    for (const word of input) score += weights.get(word)?.[i] ?? 0
    return score
  })
}

// Softmax training on fixed public examples; user prompts never update the weights.
const samples = labels.flatMap((label, target) => examples[label].map(text => ({ input: features(text), target })))
for (let epoch = 0; epoch < 20; epoch++) {
  for (const { input, target } of samples) {
    const exp = scores(input).map(Math.exp)
    const total = exp.reduce((a, b) => a + b)
    for (const word of input) {
      const row = weights.get(word) ?? [0, 0, 0]
      labels.forEach((_, i) => { row[i] += 0.2 * (Number(i === target) - exp[i] / total) })
      weights.set(word, row)
    }
  }
}

function classify(text: string, hasFiles: boolean): keyof typeof routes {
  const [quick, standard, deep] = scores(features(text))
  if (deep > Math.max(quick, standard) + 0.5) return "deep"
  if (!hasFiles && quick > Math.max(standard, deep) + 0.5) return "quick"
  return "standard"
}

function isRoute(value: unknown): value is keyof typeof routes {
  return typeof value === "string" && Object.hasOwn(routes, value)
}

export default Plugin.define({
  id: "task-router",
  async setup(ctx) {
    await ctx.session.hook("experimental.model.resolve", async (event) => {
      if (event.kind !== "primary" || event.model.id !== "task-auto") return

      // Without a stored selection, follow-ups can inherit the last assistant's concrete model.
      const session = await ctx.session.get({ sessionID: event.sessionID })
      if (!session.model) await ctx.session.switchModel({ sessionID: event.sessionID, model: event.model })

      const history = await ctx.session.context({ sessionID: event.sessionID })
      const tasks = history.filter(message => message.type === "user").slice(-2)
      const latest = tasks.at(-1)
      const saved = await ctx.storage.get(event.sessionID)
      const cache = saved && typeof saved === "object" && !Array.isArray(saved) ? saved : undefined
      const lastRoute = isRoute(cache?.route) ? cache.route : undefined
      if (lastRoute && (!latest || latest.id === cache?.message)) {
        event.model = routes[lastRoute]
        return
      }
      if (!latest) return

      const continuation = /^(?:yes|go ahead|go on|continue|do it|try again|keep going)[.!]?$/i.test(latest.text.trim())
      const previous = tasks.at(-2)
      const task = continuation && !latest.files?.length && previous ? previous : latest
      const route = lastRoute && task.id === cache?.message ? lastRoute : classify(task.text, Boolean(task.files?.length))
      await ctx.storage.set(event.sessionID, { message: latest.id, route })
      event.model = routes[route]
    }, { providerID })
  },
})
