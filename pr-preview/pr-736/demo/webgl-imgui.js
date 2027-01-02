// webgl-imgui.js
// Zero-copy WebGL2 renderer for Dear ImGui v1.93.1 draw lists produced by AfterTalkGUI.wasm.
//
// Reads `CImGui_WasiFrameHeader`, `CImGui_WasiDrawListDesc[]`, and `CImGui_WasiDrawCmd[]`
// directly out of WASM linear memory, uploads ImDrawVert / ImDrawIdx slices to dynamic GPU
// buffers, and executes scissor-clipped, HiDPI-scaled draw calls with per-command nearest/linear
// texture sampling so 32x32 Classic Mac icons and Charcoal/Geneva fonts render razor-sharp.

const VERTEX_SHADER_SRC = `#version 300 es
precision highp float;
layout(location = 0) in vec2 aPos;
layout(location = 1) in vec2 aUV;
layout(location = 2) in vec4 aColor;
uniform mat4 uProj;
out vec2 vUV;
out vec4 vColor;
void main() {
    vUV = aUV;
    vColor = aColor;
    gl_Position = uProj * vec4(aPos.xy, 0.0, 1.0);
}
`;

const FRAGMENT_SHADER_SRC = `#version 300 es
precision mediump float;
in vec2 vUV;
in vec4 vColor;
uniform sampler2D uTexture;
out vec4 outColor;
void main() {
    outColor = vColor * texture(uTexture, vUV);
}
`;

// sizeof(ImDrawVert) == 20 bytes: float x, y (0), float u, v (8), uint32 rgba (16)
const VTX_STRIDE = 20;
const DRAW_LIST_DESC_BYTES = 24;
const DRAW_CMD_BYTES = 36;

export class WebGL2ImGuiRenderer {
  constructor(canvas, options = {}) {
    this.canvas = canvas;
    this.transparent = Boolean(options.transparent);
    const gl = canvas.getContext('webgl2', {
      alpha: this.transparent,
      antialias: false,
      depth: false,
      stencil: false,
      premultipliedAlpha: false,
      preserveDrawingBuffer: true, // Allows deterministic headless screenshot capture
    });
    if (!gl) {
      throw new Error('WebGL2 is required to run AfterTalk in the browser.');
    }
    this.gl = gl;
    this.textures = new Map();
    this.nextTextureId = 1;
    this.stats = { drawCalls: 0, vertices: 0, textures: 0, glErrors: 0 };

    this._initPipeline();

    // The browser can take the context away, for example when the graphics driver restarts, and only
    // gives it back to a page that asks for it here. Everything in it is gone then.
    canvas.addEventListener('webglcontextlost', (e) => e.preventDefault());
    canvas.addEventListener('webglcontextrestored', () => {
      this._initPipeline();
      for (const entry of this.textures.values()) this._uploadTexture(entry);
    });
  }

  _compileShader(type, source) {
    const gl = this.gl;
    const shader = gl.createShader(type);
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
      const log = gl.getShaderInfoLog(shader);
      gl.deleteShader(shader);
      throw new Error(`WebGL2 shader compile error: ${log}`);
    }
    return shader;
  }

  _initPipeline() {
    const gl = this.gl;
    const vs = this._compileShader(gl.VERTEX_SHADER, VERTEX_SHADER_SRC);
    const fs = this._compileShader(gl.FRAGMENT_SHADER, FRAGMENT_SHADER_SRC);
    const prog = gl.createProgram();
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      const log = gl.getProgramInfoLog(prog);
      throw new Error(`WebGL2 program link error: ${log}`);
    }
    gl.deleteShader(vs);
    gl.deleteShader(fs);

    this.program = prog;
    this.uProjLoc = gl.getUniformLocation(prog, 'uProj');
    this.uTexLoc = gl.getUniformLocation(prog, 'uTexture');

    this.vao = gl.createVertexArray();
    this.vbo = gl.createBuffer();
    this.ibo = gl.createBuffer();

    gl.bindVertexArray(this.vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, this.vbo);
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.ibo);
    gl.enableVertexAttribArray(0);
    gl.enableVertexAttribArray(1);
    gl.enableVertexAttribArray(2);
    this._bindVertexLayout(0);
    gl.bindVertexArray(null);

    this.projMatrix = new Float32Array(16);
  }

  _bindVertexLayout(baseByteOffset) {
    const gl = this.gl;
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, VTX_STRIDE, baseByteOffset + 0);
    gl.vertexAttribPointer(1, 2, gl.FLOAT, false, VTX_STRIDE, baseByteOffset + 8);
    gl.vertexAttribPointer(2, 4, gl.UNSIGNED_BYTE, true, VTX_STRIDE, baseByteOffset + 16);
  }

  createTexture(pixelsUint8, width, height, nearest) {
    const id = this.nextTextureId++;
    // The pixels are kept for a lost context. They come from memory that the app reuses.
    const entry = { glTex: null, width, height, pixels: pixelsUint8.slice(), defaultNearest: Boolean(nearest) };
    this._uploadTexture(entry);
    this.textures.set(id, entry);
    this.stats.textures = this.textures.size;
    return id;
  }

  _uploadTexture(entry) {
    const gl = this.gl;
    const filter = entry.defaultNearest ? gl.NEAREST : gl.LINEAR;
    entry.glTex = gl.createTexture();
    entry.currentFilter = filter;

    gl.bindTexture(gl.TEXTURE_2D, entry.glTex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texImage2D(
      gl.TEXTURE_2D, 0, gl.RGBA, entry.width, entry.height, 0, gl.RGBA, gl.UNSIGNED_BYTE, entry.pixels,
    );
    gl.bindTexture(gl.TEXTURE_2D, null);
  }

  updateTexture(texId, fullPixels, fullW, fullH, rx, ry, rw, rh) {
    const entry = this.textures.get(texId);
    if (!entry) return;
    const gl = this.gl;
    gl.bindTexture(gl.TEXTURE_2D, entry.glTex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);

    if (entry.width !== fullW || entry.height !== fullH || rw <= 0 || rh <= 0) {
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, fullW, fullH, 0, gl.RGBA, gl.UNSIGNED_BYTE, fullPixels);
      entry.width = fullW;
      entry.height = fullH;
      entry.pixels = fullPixels.slice();
    } else if (rx === 0 && ry === 0 && rw === fullW && rh === fullH) {
      gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, fullW, fullH, gl.RGBA, gl.UNSIGNED_BYTE, fullPixels);
      entry.pixels.set(fullPixels);
    } else {
      // Extract tight sub-rect rows for texSubImage2D
      const sub = new Uint8Array(rw * rh * 4);
      const srcStride = fullW * 4;
      const dstStride = rw * 4;
      for (let y = 0; y < rh; y++) {
        const srcOff = (ry + y) * srcStride + rx * 4;
        const row = fullPixels.subarray(srcOff, srcOff + dstStride);
        sub.set(row, y * dstStride);
        entry.pixels.set(row, srcOff);
      }
      gl.texSubImage2D(gl.TEXTURE_2D, 0, rx, ry, rw, rh, gl.RGBA, gl.UNSIGNED_BYTE, sub);
    }
    gl.bindTexture(gl.TEXTURE_2D, null);
  }

  destroyTexture(texId) {
    const entry = this.textures.get(texId);
    if (!entry) return;
    this.gl.deleteTexture(entry.glTex);
    this.textures.delete(texId);
    this.stats.textures = this.textures.size;
  }

  renderFrame(memoryBuffer, headerPtr) {
    if (!headerPtr) return null;
    const gl = this.gl;
    const dv = new DataView(memoryBuffer);

    const displayPosX = dv.getFloat32(headerPtr + 0, true);
    const displayPosY = dv.getFloat32(headerPtr + 4, true);
    const displaySizeX = dv.getFloat32(headerPtr + 8, true);
    const displaySizeY = dv.getFloat32(headerPtr + 12, true);
    const fbScaleX = dv.getFloat32(headerPtr + 16, true);
    const fbScaleY = dv.getFloat32(headerPtr + 20, true);
    const listCount = dv.getUint32(headerPtr + 24, true);
    const listsPtr = dv.getUint32(headerPtr + 28, true);
    const cmdCount = dv.getUint32(headerPtr + 32, true);
    const cmdsPtr = dv.getUint32(headerPtr + 36, true);
    const mouseCursor = dv.getUint32(headerPtr + 40, true);
    const isDarkMode = dv.getUint32(headerPtr + 44, true) !== 0;
    const wantTextInput = dv.getUint32(headerPtr + 48, true) !== 0;

    const fbWidth = Math.round(displaySizeX * fbScaleX);
    const fbHeight = Math.round(displaySizeY * fbScaleY);
    if (fbWidth <= 0 || fbHeight <= 0 || gl.isContextLost()) {
      return { mouseCursor, isDarkMode, wantTextInput };
    }

    gl.viewport(0, 0, fbWidth, fbHeight);
    gl.disable(gl.SCISSOR_TEST);
    if (this.transparent) {
      // Transparent full-viewport desktop overlay: individual AfterTalk windows float directly on desktop
      gl.clearColor(0.0, 0.0, 0.0, 0.0);
    } else if (isDarkMode) {
      // Authentic Mac OS 9 Platinum desktop backdrop (Dark: #20202E)
      gl.clearColor(32 / 255, 32 / 255, 46 / 255, 1.0);
    } else {
      // Authentic Mac OS 9 Platinum desktop backdrop (Light: classic indigo #666699)
      gl.clearColor(102 / 255, 102 / 255, 153 / 255, 1.0);
    }
    gl.clear(gl.COLOR_BUFFER_BIT);

    if (listCount === 0 || cmdCount === 0) {
      return { mouseCursor, isDarkMode, wantTextInput };
    }

    gl.enable(gl.BLEND);
    gl.blendEquation(gl.FUNC_ADD);
    gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    gl.disable(gl.CULL_FACE);
    gl.disable(gl.DEPTH_TEST);
    gl.enable(gl.SCISSOR_TEST);

    // Orthographic projection mapping [displayPos .. displayPos + displaySize] -> NDC [-1..1]
    const L = displayPosX;
    const R = displayPosX + displaySizeX;
    const T = displayPosY;
    const B = displayPosY + displaySizeY;
    const m = this.projMatrix;
    m[0] = 2.0 / (R - L); m[1] = 0;             m[2] = 0;  m[3] = 0;
    m[4] = 0;             m[5] = 2.0 / (T - B); m[6] = 0;  m[7] = 0;
    m[8] = 0;             m[9] = 0;             m[10] = -1; m[11] = 0;
    m[12] = (R + L) / (L - R);
    m[13] = (T + B) / (B - T);
    m[14] = 0;
    m[15] = 1.0;

    gl.useProgram(this.program);
    gl.uniform1i(this.uTexLoc, 0);
    gl.uniformMatrix4fv(this.uProjLoc, false, m);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindVertexArray(this.vao);

    let drawCalls = 0;
    let totalVertices = 0;

    for (let li = 0; li < listCount; li++) {
      const lOff = listsPtr + li * DRAW_LIST_DESC_BYTES;
      const vtxPtr = dv.getUint32(lOff + 0, true);
      const vtxByteSize = dv.getUint32(lOff + 4, true);
      const idxPtr = dv.getUint32(lOff + 8, true);
      const idxByteSize = dv.getUint32(lOff + 12, true);
      const cmdOffset = dv.getUint32(lOff + 16, true);
      const listCmdCount = dv.getUint32(lOff + 20, true);

      if (vtxByteSize === 0 || idxByteSize === 0 || listCmdCount === 0) continue;

      gl.bindBuffer(gl.ARRAY_BUFFER, this.vbo);
      gl.bufferData(gl.ARRAY_BUFFER, new Uint8Array(memoryBuffer, vtxPtr, vtxByteSize), gl.STREAM_DRAW);
      gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.ibo);
      gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, new Uint8Array(memoryBuffer, idxPtr, idxByteSize), gl.STREAM_DRAW);

      totalVertices += vtxByteSize / VTX_STRIDE;
      let lastVtxOffset = -1;

      for (let ci = 0; ci < listCmdCount; ci++) {
        const cOff = cmdsPtr + (cmdOffset + ci) * DRAW_CMD_BYTES;
        const clipMinX = (dv.getFloat32(cOff + 0, true) - displayPosX) * fbScaleX;
        const clipMinY = (dv.getFloat32(cOff + 4, true) - displayPosY) * fbScaleY;
        const clipMaxX = (dv.getFloat32(cOff + 8, true) - displayPosX) * fbScaleX;
        const clipMaxY = (dv.getFloat32(cOff + 12, true) - displayPosY) * fbScaleY;
        if (clipMaxX <= clipMinX || clipMaxY <= clipMinY) continue;

        const texId = dv.getUint32(cOff + 16, true);
        const elemCount = dv.getUint32(cOff + 20, true);
        const idxOffset = dv.getUint32(cOff + 24, true);
        const vtxOffset = dv.getUint32(cOff + 28, true);
        const samplerMode = dv.getUint32(cOff + 32, true);

        const texEntry = this.textures.get(texId);
        if (!texEntry) continue;

        if (vtxOffset !== lastVtxOffset) {
          this._bindVertexLayout(vtxOffset * VTX_STRIDE);
          lastVtxOffset = vtxOffset;
        }

        const scX = Math.max(0, Math.floor(clipMinX));
        const scY = Math.max(0, Math.floor(fbHeight - clipMaxY));
        const scW = Math.max(0, Math.ceil(clipMaxX) - scX);
        const scH = Math.max(0, Math.ceil(fbHeight - clipMinY) - scY);
        gl.scissor(scX, scY, scW, scH);

        gl.bindTexture(gl.TEXTURE_2D, texEntry.glTex);
        const desiredFilter =
          samplerMode === 1 ? gl.NEAREST :
          samplerMode === 2 ? gl.LINEAR :
          (texEntry.defaultNearest ? gl.NEAREST : gl.LINEAR);
        if (texEntry.currentFilter !== desiredFilter) {
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, desiredFilter);
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, desiredFilter);
          texEntry.currentFilter = desiredFilter;
        }

        gl.drawElements(gl.TRIANGLES, elemCount, gl.UNSIGNED_SHORT, idxOffset * 2);
        drawCalls++;
      }
    }

    gl.bindVertexArray(null);
    gl.disable(gl.SCISSOR_TEST);

    const err = gl.getError();
    if (err !== gl.NO_ERROR) {
      this.stats.glErrors++;
      console.error('[AfterTalk WebGL2] GL error:', err);
    }

    this.stats.drawCalls = drawCalls;
    this.stats.vertices = totalVertices;

    return { mouseCursor, isDarkMode, wantTextInput };
  }
}
