import { error } from '@sveltejs/kit'
import { notes } from '#lib/notes.js'

export const entries = () => notes.map(({ id }) => ({ id }))

export function load({ params }) {
  return notes.find((n) => n.id === params.id) ?? error(404, 'No such note')
}
