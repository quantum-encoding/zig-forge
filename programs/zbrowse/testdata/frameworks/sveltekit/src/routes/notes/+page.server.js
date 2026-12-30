import { notes } from '#lib/notes.js'

export const load = () => ({ notes: notes.map(({ id, title }) => ({ id, title })) })
