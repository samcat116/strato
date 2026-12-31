<script setup lang="ts">
import { computed, ref } from 'vue'
import { withBase } from 'vitepress'

type Workload = { name: string; cores: number; memory: number; port: number }
const workloads: Workload[] = [
  { name: 'cache-1', cores: 1, memory: 12, port: 1 },
  { name: 'db-1', cores: 4, memory: 32, port: 1 },
  { name: 'runner-1', cores: 3, memory: 10, port: 1 },
  { name: 'runner-2', cores: 3, memory: 10, port: 1 },
  { name: 'sandbox-8c1f', cores: 1, memory: 2, port: 1 },
  { name: 'web-1', cores: 2, memory: 8, port: 1 },
  { name: 'web-2', cores: 2, memory: 8, port: 1 }
]
const sandboxes = workloads.filter((w) => w.name.startsWith('sandbox-')).length
const picked = ref('db-1')
// Hands out squares in order, so each workload owns one run of them.
function squares(total: number, size: (w: Workload) => number) {
  const owners = workloads.flatMap((w) => Array<string>(size(w)).fill(w.name))
  return Array.from({ length: total }, (_, i) => owners[i] ?? '')
}
const cores = squares(32, (w) => w.cores)
const memory = squares(64, (w) => w.memory / 2)
const freeCores = cores.filter((o) => !o).length
const freeMemory = memory.filter((o) => !o).length * 2
const current = computed(() => workloads.find((w) => w.name === picked.value)!)
</script>

<template>
  <div class="hero">
    <div class="intro">
      <h1>Your own cloud, on your own hardware</h1>
      <div>
        <p>Strato turns Linux hosts into a private cloud: virtual machines, sandboxes, networks and access control, from one control plane.</p>
        <p class="actions">
          <a class="primary" :href="withBase('/guide/getting-started')">Get started</a>
          <a :href="withBase('/architecture/overview')">See how it works</a>
        </p>
      </div>
    </div>

    <figure>
      <div class="host">
        <div>
          <p class="label"><b>CPU</b><span>{{ freeCores }} of 32 cores free</span></p>
          <div class="squares cpu"><i v-for="(o, i) in cores" :key="i" :class="{ used: o, on: o === picked }" /></div>
        </div>
        <div>
          <p class="label"><b>Memory</b><span>{{ freeMemory }} of 128 GiB free</span></p>
          <div class="squares mem"><i v-for="(o, i) in memory" :key="i" :class="{ used: o, on: o === picked }" /></div>
        </div>
        <div class="list">
          <p class="label"><b>{{ workloads.length - sandboxes }} VMs, {{ sandboxes }} sandbox</b></p>
          <button v-for="w in workloads" :key="w.name" type="button" :aria-pressed="picked === w.name"
            @click="picked = w.name" @mouseenter="picked = w.name" @focus="picked = w.name">
            <span>{{ w.name }}</span><span>{{ w.cores }} {{ w.cores === 1 ? 'core' : 'cores' }}</span><span>{{ w.memory }} GiB</span>
          </button>
        </div>
      </div>
      <div class="ports" aria-hidden="true">
        <div><svg viewBox="0 0 80 76"><rect x=".75" y=".75" width="78.5" height="34" rx="5" /><rect class="cage" x="8" y="8" width="64" height="19" rx="2" /><circle cx="29" cy="17.5" r="4.5" /><circle cx="51" cy="17.5" r="4.5" /><path d="M40 35v41" /></svg><code>host and tunnels</code></div>
        <div class="on"><svg viewBox="0 0 80 76"><rect x=".75" y=".75" width="78.5" height="34" rx="5" /><rect class="cage" x="8" y="8" width="64" height="19" rx="2" /><circle cx="29" cy="17.5" r="4.5" /><circle cx="51" cy="17.5" r="4.5" /><path d="M40 35v41" /></svg><code>VM uplink</code></div>
      </div>
      <figcaption>An example host. <b>{{ current.name }}</b> has {{ current.cores }} of its 32 cores and {{ current.memory }} of its 128 GiB.</figcaption>
    </figure>
  </div>
</template>

<style scoped>
.hero { max-width: 1200px; margin: 0 auto; padding: 56px 24px 8px; box-sizing: border-box; }

.intro { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1fr); gap: 40px; align-items: end; }
h1 { font-size: clamp(34px, 4.4vw, 56px); line-height: 1.02; letter-spacing: -.04em; font-weight: 600; text-wrap: balance; }
.intro p { font-size: 18px; line-height: 1.5; color: var(--quiet); max-width: 34em; }
.actions { display: flex; flex-wrap: wrap; gap: 10px; margin-top: 20px; }
.actions a { font-size: 15px; font-weight: 500; color: var(--ink); padding: 9px 16px; border: 1px solid var(--vp-c-border); border-radius: 8px; }
.actions a:hover { background: var(--hover); }
.actions .primary { background: var(--ink); border-color: var(--ink); color: var(--page); }
.actions .primary:hover { background: var(--ink); opacity: .85; }
figure { margin: 48px 0 0; }
.host { display: grid; grid-template-columns: 252px 288px minmax(0, 1fr); gap: 48px; border: 2px solid var(--ink); border-radius: 10px; padding: 24px 28px 48px; }
.label { display: flex; justify-content: space-between; font-size: 14px; color: var(--quiet); margin-bottom: 12px; line-height: 20px; }
.label b { color: var(--ink); font-weight: 600; }
.squares { display: grid; gap: 4px; }
.cpu { grid-template-columns: repeat(8, 1fr); }
.mem { grid-template-columns: repeat(16, 1fr); gap: 3px; }
.squares i { aspect-ratio: 1; border: 1px solid var(--vp-c-text-3); transition: background-color .12s; }
.squares .used { background: var(--used); border-color: var(--used); }
.squares .on { background: var(--blue); border-color: var(--blue); }
button { display: grid; grid-template-columns: 1fr 72px 72px; width: 100%; text-align: right; font-size: 14px; line-height: 20px; padding: 6px 0; border-top: 1px solid var(--line); color: var(--quiet); }
button span:first-child { text-align: left; color: var(--ink); }
button[aria-pressed=true] span:first-child { color: var(--blue); font-weight: 600; }
.ports { display: flex; justify-content: space-evenly; margin-top: -18px; }
.ports div { display: grid; justify-items: center; gap: 4px; }
svg { width: 80px; fill: none; stroke: var(--ink); stroke-width: 1.5; color: var(--ink); }
svg rect:first-child { fill: var(--page); }
.cage { fill: var(--ink); } circle { fill: var(--page); stroke: none; }
.on svg path { stroke: var(--blue); stroke-width: 4; }
.ports code { font: 13px var(--vp-font-family-mono); color: var(--quiet); }
.on code { color: var(--blue); }
figcaption { margin-top: 16px; text-align: center; font-size: 14px; color: var(--quiet); }
figcaption b { color: var(--ink); font-weight: 600; }
@media (max-width: 960px) {
  .hero { padding-top: 36px; }
  .intro { grid-template-columns: minmax(0, 1fr); gap: 18px; }
  .host { grid-template-columns: minmax(0, 1fr) minmax(0, 1fr); gap: 28px; padding: 18px 18px 40px; }
  .list { grid-column: 1 / -1; }
}
@media (max-width: 560px) { .host { grid-template-columns: minmax(0, 1fr); } .cpu { grid-template-columns: repeat(16, 1fr); gap: 3px; } }
.actions a:focus-visible, button:focus-visible { outline: 2px solid var(--blue); outline-offset: 2px; }
</style>
