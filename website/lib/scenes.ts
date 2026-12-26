import type { SceneFactory } from '@/scenes/types'

// Stable, lazily-imported scene factories (three.js only loads when needed).
export const heroScene: SceneFactory = () => import('@/scenes/hero').then((m) => m.createHeroScene())
export const gameScene: SceneFactory = () => import('@/scenes/game').then((m) => m.createGameScene())
export const animeScene: SceneFactory = () => import('@/scenes/anime').then((m) => m.createAnimeScene())
export const filmScene: SceneFactory = () => import('@/scenes/film').then((m) => m.createFilmScene())
export const filmSceneFull: SceneFactory = () => import('@/scenes/film').then((m) => m.createFilmScene({ letterbox: false }))
export const roadScene: SceneFactory = () => import('@/scenes/road').then((m) => m.createRoadScene())
