"use strict";

// Minimalny generator kodów QR: wersja 10, korekcja L, tryb bajtowy (do 271 bajtów).
// Sekret 2FA powstaje i zostaje w panelu, bez zewnętrznych bibliotek i usług.
const QR = (() => {
  const SIZE = 57;
  const ECC = 18;
  const BLOCKS = [68, 68, 69, 69];
  const ALIGN = [6, 28, 50];
  const VERSION_BITS = 0x0a4d3;

  const EXP = [];
  const LOG = [];
  for (let i = 0, x = 1; i < 255; i++) {
    EXP[i] = EXP[i + 255] = x;
    LOG[x] = i;
    x <<= 1;
    if (x & 256) x ^= 0x11d;
  }
  const multiply = (a, b) => (a && b ? EXP[LOG[a] + LOG[b]] : 0);

  function errorCorrection(data) {
    let generator = [1];
    for (let i = 0; i < ECC; i++) {
      const next = [...generator, 0];
      generator.forEach((value, j) => { next[j + 1] ^= multiply(value, EXP[i]); });
      generator = next;
    }
    const rest = [...data, ...Array(ECC).fill(0)];
    for (let i = 0; i < data.length; i++) {
      const factor = rest[i];
      generator.forEach((value, j) => { rest[i + j] ^= multiply(value, factor); });
    }
    return rest.slice(data.length);
  }

  function codewords(text) {
    const bytes = [...new TextEncoder().encode(text)];
    const capacity = BLOCKS.reduce((sum, length) => sum + length, 0);
    if (bytes.length > capacity - 3) throw new Error("Za długi tekst dla kodu QR.");
    let bits = `0100${bytes.length.toString(2).padStart(16, "0")}`;
    bits += `${bytes.map((byte) => byte.toString(2).padStart(8, "0")).join("")}0000`;
    const data = bits.match(/.{8}/g).map((byte) => parseInt(byte, 2));
    for (let pad = 0xec; data.length < capacity; pad ^= 0xec ^ 0x11) data.push(pad);

    let offset = 0;
    const blocks = BLOCKS.map((length) => data.slice(offset, offset += length));
    const interleave = (lists) => Array.from({ length: Math.max(...lists.map((list) => list.length)) },
      (_, i) => lists.filter((list) => i < list.length).map((list) => list[i])).flat();
    return [...interleave(blocks), ...interleave(blocks.map(errorCorrection))];
  }

  function matrix(text) {
    const cells = Array.from({ length: SIZE }, () => Array(SIZE).fill(null));
    const set = (row, column, dark) => { if (cells[row]?.[column] !== undefined) cells[row][column] = Boolean(dark); };
    const square = (row, column, radius, isDark) => {
      for (let y = -radius; y <= radius; y++) {
        for (let x = -radius; x <= radius; x++) set(row + y, column + x, isDark(Math.max(Math.abs(x), Math.abs(y))));
      }
    };

    for (const [row, column] of [[3, 3], [3, SIZE - 4], [SIZE - 4, 3]]) square(row, column, 4, (d) => d !== 2 && d !== 4);
    for (let i = 8; i < SIZE - 8; i++) { set(6, i, i % 2 === 0); set(i, 6, i % 2 === 0); }
    for (const row of ALIGN) {
      for (const column of ALIGN) {
        if ((row === 6 && column !== 28) || (column === 6 && row !== 28)) continue;
        square(row, column, 2, (d) => d !== 1);
      }
    }
    for (let i = 0; i < 18; i++) {
      const dark = (VERSION_BITS >> i) & 1;
      const a = Math.floor(i / 3);
      const b = SIZE - 11 + (i % 3);
      set(a, b, dark);
      set(b, a, dark);
    }

    // Korekcja L (01) i maska 0.
    const format = 0b01000;
    let remainder = format;
    for (let i = 0; i < 10; i++) remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537);
    const formatBits = ((format << 10) | remainder) ^ 0x5412;
    const bit = (i) => (formatBits >> i) & 1;
    for (let i = 0; i < 6; i++) { set(i, 8, bit(i)); set(8, 5 - i, bit(9 + i)); }
    set(7, 8, bit(6)); set(8, 8, bit(7)); set(8, 7, bit(8));
    for (let i = 0; i < 8; i++) set(8, SIZE - 1 - i, bit(i));
    for (let i = 8; i < 15; i++) set(SIZE - 15 + i, 8, bit(i));
    set(SIZE - 8, 8, true);

    const stream = codewords(text).map((byte) => byte.toString(2).padStart(8, "0")).join("");
    let index = 0;
    let upward = true;
    for (let right = SIZE - 1; right > 0; right -= 2) {
      if (right === 6) right = 5;
      for (let step = 0; step < SIZE; step++) {
        const row = upward ? SIZE - 1 - step : step;
        for (const column of [right, right - 1]) {
          if (cells[row][column] !== null) continue;
          cells[row][column] = (stream[index++] === "1") !== ((row + column) % 2 === 0);
        }
      }
      upward = !upward;
    }
    return cells;
  }

  function draw(canvas, text, scale = 4) {
    const quiet = 4;
    const context = canvas.getContext("2d");
    canvas.width = canvas.height = (SIZE + 2 * quiet) * scale;
    context.fillStyle = "#fff";
    context.fillRect(0, 0, canvas.width, canvas.height);
    context.fillStyle = "#000";
    matrix(text).forEach((cells, row) => cells.forEach((dark, column) => {
      if (dark) context.fillRect((column + quiet) * scale, (row + quiet) * scale, scale, scale);
    }));
  }

  return { matrix, draw };
})();
