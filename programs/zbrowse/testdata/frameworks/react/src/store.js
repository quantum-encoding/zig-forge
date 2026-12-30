import { create } from 'zustand'

export const useTasks = create((set) => ({
  tasks: [],
  state: 'idle',
  error: null,
  async load(url = '/tasks.json') {
    set({ state: 'loading', error: null })
    try {
      const r = await fetch(url)
      if (!r.ok) throw new Error(`HTTP ${r.status}`)
      set({ tasks: await r.json(), state: 'ready' })
    } catch (e) {
      set({ state: 'failed', error: e.message })
    }
  },
  add: (title) => set((s) => ({ tasks: [...s.tasks, { id: Math.max(0, ...s.tasks.map((t) => t.id)) + 1, title, done: false }] })),
  toggle: (id) => set((s) => ({ tasks: s.tasks.map((t) => (t.id === id ? { ...t, done: !t.done } : t)) })),
  remove: (id) => set((s) => ({ tasks: s.tasks.filter((t) => t.id !== id) })),
  reverse: () => set((s) => ({ tasks: [...s.tasks].reverse() })),
  sort: () => set((s) => ({ tasks: [...s.tasks].sort((a, b) => a.title.localeCompare(b.title)) })),
}))
