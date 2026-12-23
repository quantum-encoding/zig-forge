// Poses of Khronos' sample models as three.js computes them, for src/glb_tests.zig.
// Usage: npm i three@0.180.0 somewhere, then from there
//   node gen_glb_anchors.mjs <zplay>/testdata/glb > <zplay>/testdata/glb/anchors.txt
// A line is: file, clip, seconds, kind, number, then x y z in the world.
// Kinds: a node's place, where its own x and z axes go, and a skinned vertex's place.
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { pathToFileURL } from 'node:url'
const need = createRequire(process.cwd() + '/')
const THREE = await import(pathToFileURL(need.resolve('three').replace('three.cjs', 'three.module.js')))
const { GLTFLoader } = await import(pathToFileURL(need.resolve('three/examples/jsm/loaders/GLTFLoader.js')))
globalThis.self = globalThis

// Without pictures, which need a browser.
function bare(b) {
  const n = b.readUInt32LE(12)
  const j = JSON.parse(b.subarray(20, 20 + n))
  delete j.images; delete j.textures; delete j.materials
  for (const m of j.meshes) for (const p of m.primitives) delete p.material
  let t = Buffer.from(JSON.stringify(j))
  t = Buffer.concat([t, Buffer.alloc((4 - t.length % 4) % 4, 0x20)])
  const head = Buffer.alloc(20)
  head.write('glTF'); head.writeUInt32LE(2, 4); head.writeUInt32LE(20 + t.length + b.length - 20 - n, 8)
  head.writeUInt32LE(t.length, 12); head.write('JSON', 16)
  const o = Buffer.concat([head, t, b.subarray(20 + n)])
  return { json: j, bytes: o.buffer.slice(o.byteOffset, o.byteOffset + o.length) }
}
const say = (...a) => console.log(a.map((x) => typeof x === 'number' && !Number.isInteger(x) ? x.toFixed(5) : x).join(' '))
for (const [name, times] of [['Fox', [0, 0.31, 0.77]], ['RiggedSimple', [0.1, 1.3]], ['InterpolationTest', [0.4, 1.1]]]) {
  const { json, bytes } = bare(readFileSync(`${process.argv[2]}/${name}.glb`))
  const g = await new GLTFLoader().parseAsync(bytes, '')
  const nodes = await Promise.all(json.nodes.map((_, i) => g.parser.getDependency('node', i)))
  g.animations.forEach((clip, c) => {
    for (const t of times) {
      if (t > clip.duration) continue
      const mix = new THREE.AnimationMixer(g.scene)
      const action = mix.clipAction(clip)
      action.play()
      mix.setTime(t)
      g.scene.updateMatrixWorld(true)
      const v = new THREE.Vector3()
      nodes.forEach((n, i) => {
        const e = n.matrixWorld.elements
        say(name, c, t, 'node', i, e[12], e[13], e[14])
        say(name, c, t, 'xaxis', i, e[0], e[1], e[2])
        say(name, c, t, 'zaxis', i, e[8], e[9], e[10])
      })
      nodes.forEach((n) => n.traverse((q) => {
        if (!q.isSkinnedMesh) return
        q.skeleton.update()
        const count = q.geometry.attributes.position.count
        for (let i = 0; i < count; i += Math.ceil(count / 12)) { q.getVertexPosition(i, v); v.applyMatrix4(q.matrixWorld); say(name, c, t, 'vertex', i, v.x, v.y, v.z) }
      }))
      mix.stopAllAction()
    }
  })
}
