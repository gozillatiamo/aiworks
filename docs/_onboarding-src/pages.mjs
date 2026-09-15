/* The single source of page order, file names and nav labels for the onboarding set.
 * `blurb` is used for the generated hero on every page except the overview, which
 * authors its own hero in parts/00-overview.html. */
export default [
  {
    file: "onboarding.html",
    nav: "00 · Overview",
    title: "OFB onboarding — the big picture",
    parts: ["00-overview.html"]
  },
  {
    file: "onboarding-ecosystem.html",
    nav: "01 · What we build",
    title: "What we build, and the 23 repos that build it",
    eyebrow: "Onboarding · 01",
    heading: "What we build & the ecosystem map",
    blurb: "The words we use for the product, and the 23 repositories in 7 tiers that make it. Read this once in week one; you will recognise every name afterwards.",
    parts: ["20-what-we-build.html", "30-ecosystem.html"]
  },
  {
    file: "onboarding-architecture.html",
    nav: "02 · Architecture",
    title: "Architecture — six views of one system",
    eyebrow: "Onboarding · 02",
    heading: "Architecture",
    blurb: "The picture book. Six diagrams, from the system context down to who owns which store, plus the traps that catch newcomers.",
    parts: ["40-architecture.html"]
  },
  {
    file: "onboarding-runtime.html",
    nav: "03 · Runtime & infra",
    title: "Runtime and infrastructure — where the code actually runs",
    eyebrow: "Onboarding · 03",
    heading: "Runtime & infrastructure",
    blurb: "The lookup page. Databases, Redis streams, GCP, CI/CD, which branch deploys where, and which port each service listens on.",
    parts: ["50-runtime.html"]
  },
  {
    file: "onboarding-pipeline.html",
    nav: "04 · How we work",
    title: "How we work — the agent-assisted delivery pipeline",
    eyebrow: "Onboarding · 04",
    heading: "How we work",
    blurb: "Adapters, the ticket lifecycle, the dev-cycle phases, the review ledger and the gates. Read once, return to at every gate.",
    parts: ["60-pipeline.html"]
  },
  {
    file: "onboarding-dev.html",
    nav: "05 · Developer path",
    title: "Developer onboarding path",
    eyebrow: "Onboarding · 05",
    heading: "Developer path",
    blurb: "Your first day, your first ticket, and the rules you must not break while writing code here.",
    parts: ["70-dev-track.html"]
  },
  {
    file: "onboarding-qa.html",
    nav: "06 · QA path",
    title: "QA onboarding path",
    eyebrow: "Onboarding · 06",
    heading: "QA path",
    blurb: "Your first day, the artifact chain every QA step writes, and how a verdict reaches the ticket.",
    parts: ["80-qa-track.html"]
  },
  {
    file: "onboarding-reference.html",
    nav: "07 · Reference",
    title: "Reference — where to look next, open gaps, cheat sheet",
    eyebrow: "Onboarding · 07",
    heading: "Reference",
    blurb: "The page to bookmark: the annotated index of where to read next, the ten open questions with named owners, and the one-page cheat sheet.",
    parts: ["90-where-next.html", "95-open-gaps.html", "97-cheat-sheet.html"]
  }
];
