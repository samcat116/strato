<script setup lang="ts">
import { withBase } from 'vitepress'
// Spread by fixed steps rather than at random, so the server and the browser draw the same sky.
const stars = Array.from({ length: 70 }, (_, i) => {
  const y = ((i * 181) % 300) + 6
  return { x: (i * 397) % 1600, y, r: i % 9 ? 1 : 1.9, opacity: 0.75 - y / 420 }
})
</script>

<template>
  <div class="sky">
    <svg class="scene" viewBox="0 0 1600 760" preserveAspectRatio="xMidYMax slice" aria-hidden="true">
      <defs>
        <linearGradient id="far" x1="0" y1="0" x2="0" y2="1"><stop class="far-top" offset="0" /><stop class="far-end" offset="1" /></linearGradient>
        <linearGradient id="near" x1="0" y1="0" x2="0" y2="1"><stop class="near-top" offset="0" /><stop class="near-end" offset="1" /></linearGradient>
      </defs>
      <g fill="#fff"><circle v-for="(s, i) in stars" :key="i" :cx="s.x" :cy="s.y" :r="s.r" :opacity="s.opacity" /></g>
      <path d="M0 610Q800 500 1600 610V760H0Z" fill="url(#far)" opacity=".75" />
      <path d="M0 640c60-34 130-30 170 0 50-60 150-64 200-10 60-34 130-20 160 14 70-50 160-44 210 6 60-60 180-60 230 2 60-40 130-30 170 6 60-56 170-52 220 4 50-34 150-40 240-6V760H0Z" fill="url(#far)" />
      <path d="M0 704c70-50 160-46 210 2 60-44 140-36 180 10 80-66 210-60 260 8 70-40 150-26 190 14 70-60 190-56 240 0 60-46 150-40 200 4 70-50 200-60 320-20V760H0Z" fill="url(#near)" />
    </svg>
    <div class="content">
      <div>
        <h1>Your own cloud, on your own hardware</h1>
        <p>Strato turns Linux hosts into a private cloud: virtual machines, sandboxes, networks and access control, from one control plane.</p>
        <p class="actions">
          <a class="primary" :href="withBase('/guide/getting-started')">Get started</a>
          <a :href="withBase('/architecture/overview')">See how it works</a>
        </p>
      </div>
      <svg class="balloon" viewBox="-160 -2 320 556" role="img" aria-label="A balloon carrying a server rack above the clouds">
        <defs>
          <radialGradient id="skin" cx=".34" cy=".3" r=".8"><stop offset="0" stop-color="#fff" /><stop offset=".55" stop-color="#ffe3bd" /><stop offset="1" stop-color="#f3a04a" /></radialGradient>
          <linearGradient id="rack" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#2b3f68" /><stop offset="1" stop-color="#121f3d" /></linearGradient>
        </defs>
        <path d="M0 0c96 0 158 68 158 150 0 92-86 150-128 214h-60C-72 300-158 242-158 150-158 68-96 0 0 0Z" fill="url(#skin)" />
        <path d="M0 0c40 0 66 68 66 150 0 92-36 150-52 214h-28C-30 300-66 242-66 150-66 68-40 0 0 0Z" fill="none" stroke="#d97f2b" stroke-opacity=".35" stroke-width="2.5" />
        <path d="M-26 364-40 430M26 364 40 430M0 364V430" stroke="#fff" stroke-width="2.5" />
        <rect x="-62" y="430" width="124" height="122" rx="9" fill="url(#rack)" />
        <g v-for="n in 4" :key="n">
          <rect x="-51" :y="414 + n * 27" width="102" height="20" rx="3" fill="#3d5589" />
          <circle cx="-40" :cy="424 + n * 27" r="3.2" fill="#7dffb2" />
          <path :d="`M-22 ${424 + n * 27}h58`" stroke="#8ea9dd" stroke-width="3" stroke-dasharray="7 4" />
        </g>
      </svg>
    </div>
  </div>
</template>

<style scoped>
.sky { position: relative; overflow: hidden; color: #fff; background: linear-gradient(var(--deep), #1c64cf 45%, #7cc0f7 80%, #ffe0b0); }
.far-top { stop-color: #e9f5ff; } .far-end { stop-color: #a9d3f8; }
.near-top { stop-color: #fff; } .near-end { stop-color: #c3e0fb; }
/* The same sky at night. */
.dark .sky { background: linear-gradient(var(--deep), #0d2c6b 45%, #24508f 80%, #6d6f8f); }
.dark .far-top { stop-color: #3d629b; } .dark .far-end { stop-color: #1b3868; }
.dark .near-top { stop-color: #274a80; } .dark .near-end { stop-color: #0c1a35; }
.scene { position: absolute; inset: 0; width: 100%; height: 100%; }
.content { position: relative; display: flex; justify-content: space-between; gap: 40px; max-width: 1200px; margin: 0 auto; padding: 56px 24px 100px; }
.content > div { padding-top: 34px; min-width: 0; }
h1 { font-size: clamp(38px, 5.4vw, 72px); line-height: 1; letter-spacing: -.035em; font-weight: 750; max-width: 10.5em; text-wrap: balance; }
p { max-width: 29em; text-wrap: pretty; font-size: 20px; line-height: 1.45; margin-top: 22px; }
.actions { display: flex; flex-wrap: wrap; gap: 12px; }
.actions a { font-size: 17px; font-weight: 650; padding: 11px 22px; border-radius: 99px; border: 2px solid #ffffffb0; }
.actions a:hover { background: #ffffff26; }
.actions .primary { background: var(--amber); border-color: var(--amber); color: #2b1600; }
.actions .primary:hover { background: #ffc67d; border-color: #ffc67d; }
.actions a:focus-visible { outline: 3px solid #fff; outline-offset: 2px; }
.balloon { flex: none; width: 290px; height: auto; margin-right: 40px; }
@media (max-width: 960px) { .balloon { width: 220px; margin-right: 0; } }
@media (max-width: 720px) {
  .content { flex-direction: column; align-items: center; gap: 28px; padding: 20px 24px 56px; }
  .content > div { padding-top: 24px; }
  p { font-size: 18px; }
  .balloon { width: 190px; }
}
</style>
