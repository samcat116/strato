import DefaultTheme from 'vitepress/theme'
import { h } from 'vue'
import HomeHero from './HomeHero.vue'
import PageIndex from './PageIndex.vue'
import './style.css'
export default {
  extends: DefaultTheme,
  Layout: () => h(DefaultTheme.Layout, null, {
    'nav-bar-title-before': () => h('span', { class: 'mark', 'aria-hidden': 'true' }, 'S'),
    'home-hero-before': () => h(HomeHero)
  }),
  enhanceApp({ app }) { app.component('PageIndex', PageIndex) }
}
