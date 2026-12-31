<script setup lang="ts">
import { computed } from 'vue'
import { useData, withBase } from 'vitepress'
// Built from the sidebars, so a page added there also appears here.
const { theme } = useData()
const sections = [
  { title: 'Guide', about: 'Install Strato, then use it.', path: '/guide/' },
  { title: 'Operate', about: 'Deploy, configure and keep it healthy.', path: '/deployment/' },
  { title: 'Architecture', about: 'How each part works inside.', path: '/architecture/' },
  { title: 'Develop', about: 'Change the code and test it.', path: '/development/' }
]
const rows = computed(() => sections.map((s) => ({ ...s, groups: theme.value.sidebar[s.path] })))
</script>
<template>
  <div class="page-index">
    <section v-for="s in rows" :key="s.path">
      <header><h3>{{ s.title }}</h3><p>{{ s.about }}</p></header>
      <div class="groups">
        <div v-for="g in s.groups" :key="g.text">
          <h4>{{ g.text }}</h4>
          <a v-for="i in g.items" :key="i.link" :href="withBase(i.link)">{{ i.text }}</a>
        </div>
      </div>
    </section>
  </div>
</template>
<style>
.vp-doc .page-index section { display: grid; grid-template-columns: 240px minmax(0,1fr); gap: 24px; padding: 28px 0; border-top: 1px solid var(--line); }
.vp-doc .page-index h3 { margin: 0; font-size: 24px; font-weight: 700; }
.vp-doc .page-index header p { margin: 6px 0 0; color: var(--quiet); font-size: 15px; }
.vp-doc .page-index .groups { display: grid; grid-template-columns: repeat(4, minmax(0,1fr)); gap: 24px; }
.vp-doc .page-index h4 { margin: 3px 0 8px; font-size: 13.5px; font-weight: 500; color: var(--quiet); }
.vp-doc .page-index .groups a { display: block; color: var(--ink); text-decoration: none; font-size: 14.5px; line-height: 1.35; padding: 5px 0; font-weight: 400; }
.vp-doc .page-index .groups a:hover { color: var(--blue); }
@media (max-width: 960px) { .vp-doc .page-index section { grid-template-columns: 1fr; } .vp-doc .page-index .groups { grid-template-columns: repeat(2, minmax(0,1fr)); } }
</style>
