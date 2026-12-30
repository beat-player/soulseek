#!/usr/bin/env node
// Regenerates src/assets/fonts/Icons.ttf, the face the plugin's own icons are drawn from, from the
// SVGs in icons/. build.lua embeds it as the module `beat-soulseek.beat.icon_font` on every build,
// so the bundle carries it; rerun this after changing an SVG and commit the face.
// `src/init.lua` registers each glyph with `beat.icon`; the codepoints below must match it.
//
//   npm install --no-save svgicons2svgfont svg2ttf
//   node tools/build-icon-font.cjs
//
// `soulseek.svg` is Soulseek's bird, traced cell for cell from its pixel-art logo.
const fs = require("node:fs");
const path = require("node:path");
const { SVGIcons2SVGFontStream } = require("svgicons2svgfont");
const svg2ttf = require("svg2ttf");

const root = path.resolve(__dirname, "..");
const source = path.join(root, "icons");
const output = path.join(root, "src", "assets", "fonts", "Icons.ttf");

const icons = [
	["soulseek", 0xE000, "soulseek"],
];

const font = new SVGIcons2SVGFontStream({
	fontName: "beat-soulseek-icons",
	normalize: true,
	centerHorizontally: true,
	centerVertically: true,
	fontHeight: 1000,
	descent: 0,
});

const chunks = [];
font.on("data", (chunk) => chunks.push(chunk));
font.on("error", (error) => { throw error; });
font.on("end", () => {
	const ttf = svg2ttf(chunks.join(""), { fontName: "beat-soulseek-icons", version: "1.0", ts: 0 });
	const bytes = Buffer.from(ttf.buffer);
	fs.mkdirSync(path.dirname(output), { recursive: true });
	fs.writeFileSync(output, bytes);
	console.log(`wrote ${path.relative(root, output)} (${bytes.byteLength} bytes)`);
});

for (const [name, codepoint, file] of icons) {
	const glyph = fs.createReadStream(path.join(source, `${file}.svg`));
	glyph.metadata = { unicode: [String.fromCodePoint(codepoint)], name };
	font.write(glyph);
}
font.end();
