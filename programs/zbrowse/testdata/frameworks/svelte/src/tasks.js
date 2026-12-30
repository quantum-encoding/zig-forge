import { derived, writable } from 'svelte/store'

export const tasks = writable([])
export const left = derived(tasks, ($tasks) => $tasks.filter((t) => !t.done).length)
export const status = writable({ state: 'idle', error: null })

export async function load(url = '/tasks.json') {
  status.set({ state: 'loading', error: null })
  try {
    const r = await fetch(url)
    if (!r.ok) throw new Error(`HTTP ${r.status}`)
    tasks.set(await r.json())
    status.set({ state: 'ready', error: null })
  } catch (e) {
    status.set({ state: 'failed', error: e.message })
  }
}

export const add = (title) => tasks.update((l) => [...l, { id: Math.max(0, ...l.map((t) => t.id)) + 1, title, done: false }])
export const toggle = (id) => tasks.update((l) => l.map((t) => (t.id === id ? { ...t, done: !t.done } : t)))
export const remove = (id) => tasks.update((l) => l.filter((t) => t.id !== id))
export const reverse = () => tasks.update((l) => [...l].reverse())
export const sort = () => tasks.update((l) => [...l].sort((a, b) => a.title.localeCompare(b.title)))
