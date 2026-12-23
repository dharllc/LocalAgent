'use strict';

// A picture for the gallery to show where the image tool's would be: a kite over a
// beach, drawn here pixel by pixel and written as a PNG. Nothing is read from disk and
// no model is involved.
const zlib = require('node:zlib');

const table = Array.from({ length: 256 }, (_, index) => {
  let value = index;
  for (let bit = 0; bit < 8; bit++) value = value & 1 ? 0xedb88320 ^ (value >>> 1) : value >>> 1;
  return value >>> 0;
});

function crc(bytes) {
  let value = 0xffffffff;
  for (const byte of bytes) value = table[(value ^ byte) & 0xff] ^ (value >>> 8);
  return (value ^ 0xffffffff) >>> 0;
}

function chunk(type, data) {
  const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  const check = Buffer.alloc(4);
  check.writeUInt32BE(crc(body));
  return Buffer.concat([length, body, check]);
}

/** A PNG of `width` by `height` pixels, each coloured by `paint(x, y)` as [red, green, blue]. */
function png(width, height, paint) {
  const stride = width * 3 + 1;
  const raw = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const [red, green, blue] = paint(x, y);
      const at = y * stride + 1 + x * 3;
      raw[at] = red;
      raw[at + 1] = green;
      raw[at + 2] = blue;
    }
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', header),
    chunk('IDAT', zlib.deflateSync(raw, { level: 9 })),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

const mix = (from, to, amount) => from.map((value, index) => Math.round(value + (to[index] - value) * amount));
const clamp = (value) => Math.min(1, Math.max(0, value));

// A bright red diamond kite over a beach, in whatever size is asked for.
function scene(width, height) {
  const sky = [[42, 98, 201], [244, 196, 152]];
  const sea = [[34, 132, 150], [92, 186, 190]];
  const sand = [[236, 211, 164], [214, 180, 122]];
  const sun = { x: width * 0.74, y: height * 0.3, radius: height * 0.085 };
  const kite = { x: width * 0.3, y: height * 0.3, half: height * 0.13 };
  return png(width, height, (x, y) => {
    const v = y / height;
    let colour = v < 0.6 ? mix(sky[0], sky[1], v / 0.6) : v < 0.76 ? mix(sea[0], sea[1], (v - 0.6) / 0.16) : mix(sand[0], sand[1], (v - 0.76) / 0.24);
    const fromSun = Math.hypot(x - sun.x, y - sun.y) / sun.radius;
    if (fromSun < 3 && v < 0.6) colour = mix(colour, [255, 244, 214], clamp(1 - (fromSun - 1) / 2) * (fromSun < 1 ? 1 : 0.55));
    // The string, from the kite's tail to the sand.
    const along = (y - (kite.y + kite.half)) / (height * 0.82 - (kite.y + kite.half));
    if (along > 0 && along < 1 && Math.abs(x - (kite.x + along * along * width * 0.16)) < Math.max(1, height / 500))
      colour = mix(colour, [60, 52, 48], 0.7);
    const inKite = Math.abs(x - kite.x) / (kite.half * 0.72) + Math.abs(y - kite.y) / kite.half;
    if (inKite < 1) colour = x < kite.x === y < kite.y ? [214, 40, 40] : [236, 72, 58];
    return colour;
  });
}

const dataURL = (bytes) => 'data:image/png;base64,' + bytes.toString('base64');

/** A generated image as the app describes it in a tool row, and as `toolImage` answers for it. */
function picture(id, width = 1344, height = 768) {
  const small = 192 / Math.max(width, height);
  return {
    row: {
      id,
      label: 'Generated image',
      width,
      height,
      thumbnail: dataURL(scene(Math.round(width * small), Math.round(height * small))),
    },
    full: () => ({ id, label: 'Generated image', width, height, image: dataURL(scene(width, height)) }),
  };
}

module.exports = { png, scene, picture };
