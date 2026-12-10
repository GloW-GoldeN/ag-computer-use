import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

/**
 * ag-pilot: Windows desktop vision and automation MCP server for Antigravity.
 * Ported from momasiku/dsh-pilot (MIT License).
 */

function envInt(name, fallback) {
	const raw = process.env[name];
	if (raw === undefined || raw === '') return fallback;
	const n = Number(raw);
	return Number.isFinite(n) && n > 0 ? Math.floor(n) : fallback;
}

function envBool(name, fallback) {
	const raw = process.env[name];
	if (raw === undefined || raw === '') return fallback;
	return !['0', 'false', 'no', 'off'].includes(raw.trim().toLowerCase());
}

const config = {
	captureRetention: envInt('AG_PILOT_CAPTURE_RETENTION', 30),
	timeoutMs: envInt('AG_PILOT_TIMEOUT_MS', 20000),
	settleMs: envInt('AG_PILOT_SETTLE_MS', 250),
	stepSettleMs: envInt('AG_PILOT_STEP_SETTLE_MS', 45),
	maxSequenceSteps: envInt('AG_PILOT_MAX_SEQUENCE_STEPS', 24),
	useWorker: envBool('AG_PILOT_USE_WORKER', true),
	rulers: envBool('AG_PILOT_RULERS', true),
	maxCaptureWidth: envInt('AG_PILOT_MAX_WIDTH', 1280),
	jpegQuality: envInt('AG_PILOT_JPEG_QUALITY', 78),
	takeover: envBool('AG_PILOT_TAKEOVER', true),
	takeoverLeadMs: envInt('AG_PILOT_TAKEOVER_LEAD_MS', 1500),
	takeoverLingerMs: envInt('AG_PILOT_TAKEOVER_LINGER_MS', 8000),
	maxImageBytes: envInt('AG_PILOT_MAX_IMAGE_BYTES', 4 * 1024 * 1024)
};

function packageRoot() {
	const raw = dirname(dirname(fileURLToPath(import.meta.url)));
	try {
		return realpathSync(raw);
	} catch {
		return raw;
	}
}

function dataRoot() {
	const custom = process.env.AG_PILOT_DATA_DIR;
	const dir = typeof custom === 'string' && custom.trim().length > 0 ? resolve(custom.trim()) : join(packageRoot(), '.cache');
	mkdirSync(dir, { recursive: true });
	return dir;
}

function scratchDir() {
	const dir = join(dataRoot(), 'scratch');
	mkdirSync(dir, { recursive: true });
	return dir;
}

function captureDir() {
	const dir = join(dataRoot(), 'captures');
	mkdirSync(dir, { recursive: true });
	return dir;
}

function takeoverDir() {
	const dir = join(scratchDir(), 'takeover');
	mkdirSync(dir, { recursive: true });
	return dir;
}

function probeScript() {
	return join(packageRoot(), 'lib', 'scripts', 'desktop-probe.ps1');
}

function actionScript() {
	return join(packageRoot(), 'lib', 'scripts', 'desktop-action.ps1');
}

function workerScript() {
	return join(packageRoot(), 'lib', 'scripts', 'desktop-worker.ps1');
}

function overlayScript() {
	return join(packageRoot(), 'lib', 'scripts', '_dsh-overlay.ps1');
}

let cachedPowerShell = null;

function resolvePowerShell() {
	if (cachedPowerShell !== null) return cachedPowerShell;
	if (typeof process.env.AG_PILOT_PS === 'string' && process.env.AG_PILOT_PS.trim().length > 0) {
		cachedPowerShell = process.env.AG_PILOT_PS.trim();
		return cachedPowerShell;
	}
	const probe = spawnSync('pwsh.exe', ['-NoProfile', '-Command', '$PSVersionTable.PSVersion.Major'], {
		stdio: 'ignore',
		windowsHide: true,
		timeout: 4000
	});
	cachedPowerShell = probe.status === 0 ? 'pwsh.exe' : 'powershell.exe';
	return cachedPowerShell;
}

function psArgs(script, extraArgs = []) {
	return ['-STA', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', script, ...extraArgs];
}

let sequenceCounter = 0;

function nextToken() {
	sequenceCounter += 1;
	return `${Date.now().toString(36)}-${process.pid.toString(36)}-${sequenceCounter.toString(36)}`;
}

function parseLastJson(text) {
	const lines = text.split(/\r?\n/u);
	for (let index = lines.length - 1; index >= 0; index -= 1) {
		const line = lines[index].trim();
		if (!line.startsWith('{') || !line.endsWith('}')) continue;
		try {
			return JSON.parse(line);
		} catch {
			// Keep scanning upwards.
		}
	}
	return undefined;
}

function runHelper(script, params, signal, timeoutMs, cancelPathOverride) {
	if (!existsSync(script)) throw new Error(`ag-pilot: helper script is missing at ${script}`);
	const dir = scratchDir();
	const token = nextToken();
	const paramsPath = join(dir, `params-${token}.json`);
	const cancelPath = cancelPathOverride ?? join(dir, `cancel-${token}.txt`);
	writeFileSync(paramsPath, JSON.stringify({ ...params, cancelFile: cancelPath }), 'utf8');

	return new Promise((resolvePromise, rejectPromise) => {
		const child = spawn(resolvePowerShell(), psArgs(script, ['-ParamsPath', paramsPath]), {
			stdio: ['ignore', 'pipe', 'pipe'],
			windowsHide: true
		});
		let stdout = '';
		let stderr = '';
		let settled = false;
		let timer;

		const cleanup = () => {
			clearTimeout(timer);
			for (const file of [paramsPath, cancelPath]) {
				try {
					rmSync(file, { force: true });
				} catch {
					// Harmless leftover.
				}
			}
		};

		const finish = (fn, value) => {
			if (settled) return;
			settled = true;
			cleanup();
			fn(value);
		};

		const abort = () => {
			try {
				writeFileSync(cancelPath, 'stop', 'utf8');
			} catch {
				// Kill below is authoritative.
			}
			try {
				child.kill();
			} catch {
				// Already gone.
			}
			finish(rejectPromise, new Error('ag-pilot: the action was cancelled before it completed'));
		};

		if (signal !== undefined) {
			if (signal.aborted) {
				finish(rejectPromise, new Error('ag-pilot: the action was cancelled before it started'));
				return;
			}
			signal.addEventListener('abort', abort, { once: true });
		}

		timer = setTimeout(() => {
			try {
				child.kill();
			} catch {
				// Already gone.
			}
			finish(rejectPromise, new Error(`ag-pilot: the helper did not finish within ${timeoutMs} ms`));
		}, timeoutMs);

		child.stdout.on('data', (chunk) => {
			stdout += chunk.toString('utf8');
		});
		child.stderr.on('data', (chunk) => {
			stderr += chunk.toString('utf8');
		});
		child.on('error', (error) => {
			finish(rejectPromise, new Error(`ag-pilot: could not start PowerShell (${error.message})`));
		});
		child.on('close', (code) => {
			if (settled) return;
			signal?.removeEventListener('abort', abort);
			const payload = parseLastJson(stdout);
			if (payload === undefined) {
				const detail = stderr.trim().length > 0 ? stderr.trim() : `exit code ${code}`;
				finish(rejectPromise, new Error(`ag-pilot: the helper produced no result (${detail})`));
				return;
			}
			if (payload.ok !== true) {
				finish(rejectPromise, new Error(String(payload.error ?? 'ag-pilot: the helper reported a failure')));
				return;
			}
			finish(resolvePromise, payload);
		});
	});
}

class ActionWorker {
	constructor() {
		this.child = undefined;
		this.ready = false;
		this.failed = false;
		this.starting = undefined;
		this.waiters = [];
		this.queue = Promise.resolve();
		this.sequence = 0;
		this.buffer = '';
	}

	usable() {
		return !this.failed;
	}

	async start(timeoutMs) {
		if (this.ready) return;
		if (this.failed) throw Object.assign(new Error('ag-pilot: the action worker is unavailable'), { transport: true });
		if (this.starting !== undefined) return this.starting;
		this.starting = new Promise((resolvePromise, rejectPromise) => {
			const settle = (error) => {
				this.failed = true;
				this.starting = undefined;
				try {
					this.child?.kill();
				} catch {
					// Already gone.
				}
				rejectPromise(Object.assign(error, { transport: true }));
			};
			const timer = setTimeout(() => settle(new Error(`ag-pilot: the action worker did not start within ${timeoutMs} ms`)), timeoutMs);
			let child;
			try {
				child = spawn(resolvePowerShell(), psArgs(workerScript()), {
					stdio: ['pipe', 'pipe', 'pipe'],
					windowsHide: true
				});
			} catch (error) {
				clearTimeout(timer);
				settle(new Error(`ag-pilot: could not start the action worker (${error.message})`));
				return;
			}
			this.child = child;
			child.stdout.setEncoding('utf8');
			child.stdout.on('data', (chunk) => this.absorb(chunk));
			child.stderr.setEncoding('utf8');
			child.stderr.on('data', () => {
				// Ignore stray PowerShell stderr chatter.
			});
			child.on('error', (error) => {
				clearTimeout(timer);
				settle(new Error(`ag-pilot: the action worker failed (${error.message})`));
			});
			child.on('close', () => {
				const wasReady = this.ready;
				this.ready = false;
				this.child = undefined;
				this.starting = undefined;
				const pending = this.waiters;
				this.waiters = [];
				for (const waiter of pending) {
					waiter.reject(Object.assign(new Error('ag-pilot: the action worker exited before answering'), { transport: false }));
				}
				if (!wasReady) this.failed = true;
			});
			this.readyResolve = () => {
				clearTimeout(timer);
				this.ready = true;
				this.starting = undefined;
				resolvePromise();
			};
		});
		return this.starting;
	}

	absorb(chunk) {
		this.buffer += chunk;
		let index = this.buffer.indexOf('\n');
		while (index >= 0) {
			const line = this.buffer.slice(0, index).trim();
			this.buffer = this.buffer.slice(index + 1);
			if (line.length > 0) this.dispatch(line);
			index = this.buffer.indexOf('\n');
		}
	}

	dispatch(line) {
		let payload;
		try {
			payload = JSON.parse(line);
		} catch {
			return;
		}
		if (payload !== null && typeof payload === 'object' && payload.ready === true) {
			this.readyResolve?.();
			return;
		}
		const waiter = payload?.id === undefined
			? this.waiters.shift()
			: this.waiters.findIndex((entry) => entry.id === payload.id);
		const claim = typeof waiter === 'number' ? (waiter < 0 ? undefined : this.waiters.splice(waiter, 1)[0]) : waiter;
		if (claim === undefined) return;
		claim.settle(payload);
	}

	request(payload, options) {
		const run = async () => {
			const started = Date.now();
			await this.start(Math.max(options.timeoutMs, 30000));
			const id = `r${(this.sequence += 1)}`;
			const budget = Math.max(1000, options.timeoutMs - (Date.now() - started));
			return await this.exchange({ ...payload, id }, id, budget, options);
		};
		const result = this.queue.then(run, run);
		this.queue = result.then(() => undefined, () => undefined);
		return result;
	}

	exchange(payload, id, timeoutMs, options) {
		return new Promise((resolvePromise, rejectPromise) => {
			let settled = false;
			const finish = (fn, value) => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				options.signal?.removeEventListener('abort', abort);
				const index = this.waiters.indexOf(waiter);
				if (index >= 0) this.waiters.splice(index, 1);
				fn(value);
			};
			const waiter = {
				id,
				settle: (value) => {
					if (value.ok === true) finish(resolvePromise, value);
					else finish(rejectPromise, Object.assign(new Error(String(value.error ?? 'ag-pilot: the action failed')), { cancelled: value.cancelled === true }));
				},
				reject: (error) => finish(rejectPromise, error)
			};
			const abort = () => {
				try {
					if (typeof payload.cancelFile === 'string') writeFileSync(payload.cancelFile, 'stop', 'utf8');
				} catch {
					// Ignore.
				}
			};
			const timer = setTimeout(() => {
				try {
					this.child?.kill();
				} catch {
					// Already gone.
				}
				finish(rejectPromise, Object.assign(new Error(`ag-pilot: the action did not finish within ${timeoutMs} ms`), { transport: false }));
			}, timeoutMs);
			this.waiters.push(waiter);
			if (options.signal !== undefined) {
				if (options.signal.aborted) abort();
				else options.signal.addEventListener('abort', abort, { once: true });
			}
			try {
				this.child.stdin.write(`${Buffer.from(JSON.stringify(payload), 'utf8').toString('base64')}\n`);
			} catch (error) {
				finish(rejectPromise, Object.assign(new Error(`ag-pilot: could not reach the action worker (${error.message})`), { transport: true }));
			}
		});
	}

	async stop() {
		const child = this.child;
		if (child === undefined) return;
		try {
			child.stdin.write(`${Buffer.from('{"quit":true}', 'utf8').toString('base64')}\n`);
		} catch {
			// Fall through to kill.
		}
		await new Promise((resolvePromise) => {
			const timer = setTimeout(() => {
				try {
					child.kill();
				} catch {
					// Already gone.
				}
				resolvePromise();
			}, 1500);
			child.once('close', () => {
				clearTimeout(timer);
				resolvePromise();
			});
		});
		this.ready = false;
		this.child = undefined;
	}
}

const actionWorker = new ActionWorker();

function warmWorker() {
	if (config.useWorker === false) return;
	void actionWorker.start(30000).catch(() => undefined);
}

let overlayProcess = null;
let lingerTimer = null;
let pendingCancels = [];
let lingeringShowFile = null;

function beginTakeover(cancelPath) {
	if (config.takeover === false) return null;
	let dir;
	try {
		dir = takeoverDir();
		if (lingerTimer !== null) {
			clearTimeout(lingerTimer);
			lingerTimer = null;
		}
		writeFileSync(join(dir, 'show.txt'), cancelPath, 'utf8');
	} catch {
		return null;
	}
	if (overlayProcess !== null && overlayProcess.exitCode === null) return dir;
	try {
		overlayProcess = spawn(resolvePowerShell(), psArgs(overlayScript(), ['-StateDir', dir]), {
			stdio: 'ignore',
			windowsHide: true
		});
		overlayProcess.on('exit', () => {
			overlayProcess = null;
		});
		overlayProcess.on('error', () => {
			overlayProcess = null;
		});
		overlayProcess.unref();
	} catch {
		overlayProcess = null;
	}
	return dir;
}

function endTakeover(dir, cancelPath, lingerMs = config.takeoverLingerMs) {
	if (typeof cancelPath === 'string') pendingCancels.push(cancelPath);
	if (dir === null) return;
	if (lingerTimer !== null) clearTimeout(lingerTimer);
	const wait = Number.isFinite(lingerMs) && lingerMs > 0 ? lingerMs : 8000;
	lingeringShowFile = join(dir, 'show.txt');
	lingerTimer = setTimeout(() => {
		lingerTimer = null;
		lingeringShowFile = null;
		try {
			rmSync(join(dir, 'show.txt'), { force: true });
		} catch {
			// Ignore.
		}
		for (const stale of pendingCancels) {
			try {
				rmSync(stale, { force: true });
			} catch {
				// Ignore.
			}
		}
		pendingCancels = [];
	}, wait);
	if (typeof lingerTimer.unref === 'function') lingerTimer.unref();
}

function tookEsc(dir, sinceMs) {
	if (dir === null) return false;
	try {
		return statSync(join(dir, 'esc.txt')).mtimeMs >= sinceMs;
	} catch {
		return false;
	}
}

// Wait until the takeover banner is actually visible on screen (shown.txt) plus
// takeoverLeadMs (~1.5s) on a fresh takeover so the user sees the notice before
// the mouse is locked or moved. Consecutive actions while already shown proceed immediately.
async function waitForTakeoverReady(dir, cancelPath, signal) {
	if (dir === null || config.takeover === false || config.takeoverLeadMs <= 0) return;
	const shownFile = join(dir, 'shown.txt');
	const checkCancelled = () => {
		if (signal?.aborted) {
			throw Object.assign(new Error('ag-pilot: cancelled before takeover'), { cancelled: true });
		}
		if (stopRequested(cancelPath)) {
			throw Object.assign(new Error('ag-pilot: the person pressed Esc and cancelled this action'), { cancelled: true });
		}
	};

	const appearDeadline = Date.now() + 4000;
	let shownAt = null;
	while (Date.now() < appearDeadline) {
		checkCancelled();
		if (existsSync(shownFile)) {
			try {
				const parsed = Number(readFileSync(shownFile, 'utf8').trim());
				shownAt = Number.isFinite(parsed) && parsed > 0 ? parsed : Date.now();
			} catch {
				shownAt = Date.now();
			}
			break;
		}
		await new Promise((r) => setTimeout(r, 30));
	}
	if (shownAt === null) shownAt = Date.now();

	const readyAt = shownAt + config.takeoverLeadMs;
	while (Date.now() < readyAt) {
		checkCancelled();
		await new Promise((r) => setTimeout(r, Math.min(40, Math.max(10, readyAt - Date.now()))));
	}
	checkCancelled();
}

const MUTE_WAIT_MS = 120;
const MUTE_POLL_MS = 5;

async function muteOverlayForCapture() {
	if (config.takeover === false) return async () => {};
	const dir = takeoverDir();
	const mute = join(dir, 'mute.txt');
	const muted = join(dir, 'muted.txt');
	try {
		if (!existsSync(join(dir, 'show.txt'))) return async () => {};
		writeFileSync(mute, '1', 'utf8');
		const deadline = Date.now() + MUTE_WAIT_MS;
		while (Date.now() < deadline) {
			if (existsSync(muted)) break;
			await new Promise((r) => setTimeout(r, MUTE_POLL_MS));
		}
	} catch {
		return async () => {};
	}
	return async () => {
		try {
			rmSync(mute, { force: true });
		} catch {
			// Overlay clears muted.txt itself.
		}
	};
}

const READ_ONLY_ACTIONS = new Set(['windows', 'controls']);

async function runAction(params, options, cancelPathOverride) {
	const readOnly = READ_ONLY_ACTIONS.has(String(params?.action ?? ''));
	const ownsRing = cancelPathOverride === undefined && !readOnly;
	const cancelPath = cancelPathOverride ?? join(scratchDir(), `cancel-${nextToken()}.txt`);
	const startedAt = Date.now();
	const takeDir = ownsRing ? beginTakeover(cancelPath) : null;
	try {
		if (ownsRing) await waitForTakeoverReady(takeDir, cancelPath, options.signal);
		if (config.useWorker === false || !actionWorker.usable()) {
			return await runHelper(actionScript(), params, options.signal, options.timeoutMs, cancelPath);
		}
		try {
			return await actionWorker.request({ ...params, cancelFile: cancelPath }, options);
		} catch (error) {
			if (error?.transport === true) {
				return await runHelper(actionScript(), params, options.signal, options.timeoutMs, cancelPath);
			}
			if (error?.cancelled === true && tookEsc(takeDir, startedAt)) {
				throw Object.assign(new Error('ag-pilot: the person pressed Esc and cancelled this action'), { cancelled: true });
			}
			throw error;
		}
	} finally {
		endTakeover(takeDir, ownsRing ? cancelPath : undefined, config.takeoverLingerMs);
	}
}

async function runCapture(params, options) {
	const restore = await muteOverlayForCapture();
	try {
		if (config.useWorker === false || !actionWorker.usable()) {
			return await runHelper(probeScript(), params, options.signal, options.timeoutMs);
		}
		try {
			return await actionWorker.request({ ...params, kind: 'capture' }, options);
		} catch (error) {
			if (error?.cancelled === true) throw error;
			return runHelper(probeScript(), params, options.signal, options.timeoutMs);
		}
	} finally {
		await restore();
	}
}

function pruneCaptures(dir, retention) {
	if (!Number.isFinite(retention) || retention < 1) return;
	try {
		const entries = readdirSync(dir)
			.filter((entry) => /\.(png|jpe?g)$/i.test(entry))
			.map((entry) => {
				const full = join(dir, entry);
				try {
					return { full, mtime: statSync(full).mtimeMs };
				} catch {
					return undefined;
				}
			})
			.filter((entry) => entry !== undefined)
			.sort((left, right) => right.mtime - left.mtime);
		for (const entry of entries.slice(retention)) {
			try {
				rmSync(entry.full, { force: true });
			} catch {
				// Ignore.
			}
		}
	} catch {
		// Ignore.
	}
}

function captureParams(args) {
	const params = { includeCursor: true };
	if (typeof args.screen === 'string' && args.screen.trim().length > 0) params.screen = args.screen.trim();
	if (typeof args.region === 'string' && args.region.trim().length > 0) params.region = args.region.trim();
	if (typeof args.window === 'string' && args.window.trim().length > 0) params.window = args.window.trim();
	if (typeof args.hwnd === 'string' && args.hwnd.trim().length > 0) params.hwnd = args.hwnd.trim();
	if (args.foreground === true) params.foreground = true;
	if (args.includeCursor === false) params.includeCursor = false;
	return params;
}

function screenEntryOf(screen) {
	return { device: screen.device, primary: screen.primary, bounds: screen.bounds };
}

function windowInfoOf(window) {
	if (window === null || window === undefined) return undefined;
	return {
		handle: window.handle,
		title: window.title,
		...(window.class === undefined ? {} : { class: window.class }),
		process: window.process,
		pid: window.pid,
		bounds: window.bounds,
		...(window.visible === undefined ? {} : { visible: window.visible }),
		...(window.minimized === undefined ? {} : { minimized: window.minimized }),
		...(window.foreground === undefined ? {} : { foreground: window.foreground })
	};
}

function frameHashOf(file) {
	try {
		return createHash('sha256').update(readFileSync(file)).digest('hex').slice(0, 16);
	} catch {
		return undefined;
	}
}

let lastFrameHash = undefined;

async function capture(args, options) {
	const dir = captureDir();
	const fullRes = args.fullRes === true;
	const ext = fullRes ? 'png' : 'jpg';
	const file = join(dir, `screen-${nextToken()}.${ext}`);
	const useRulers = args.rulers ?? config.rulers;
	const probe = await runCapture({
		...captureParams(args),
		rulers: useRulers,
		maxWidth: fullRes ? 0 : config.maxCaptureWidth,
		jpegQuality: config.jpegQuality,
		out: file
	}, options);
	pruneCaptures(dir, config.captureRetention);

	const result = {
		path: probe.path,
		kind: probe.kind,
		imageWidth: probe.imageWidth,
		imageHeight: probe.imageHeight,
		physicalWidth: probe.physicalWidth ?? probe.imageWidth,
		physicalHeight: probe.physicalHeight ?? probe.imageHeight,
		imageMime: probe.mimeType ?? (fullRes ? 'image/png' : 'image/jpeg'),
		originX: probe.originX,
		originY: probe.originY,
		scale: probe.scale,
		rulers: useRulers,
		screens: (probe.screens ?? []).map(screenEntryOf),
		cursor: probe.cursor,
		foregroundWindow: windowInfoOf(probe.foregroundWindow),
		...(probe.capturedAt === undefined ? {} : { capturedAt: probe.capturedAt })
	};

	const hash = frameHashOf(probe.path);
	if (hash !== undefined) {
		result.frameHash = hash;
		const previous = lastFrameHash;
		lastFrameHash = hash;
		if (previous === hash && args.forceImage !== true) {
			result.unchanged = true;
			result.imageSkipped = 'identical to the previous frame, so it was not attached again; pass forceImage: true to see it anyway';
			return result;
		}
	}

	const bytes = readFileSync(probe.path);
	if (bytes.byteLength > config.maxImageBytes) {
		result.imageError = `frame is ${bytes.byteLength} bytes (limit ${config.maxImageBytes}); narrow it with window or region, or read the saved file directly`;
		return result;
	}

	result.imageBase64 = bytes.toString('base64');
	result.imageBytes = bytes.byteLength;
	return result;
}

function coordinateContract(value) {
	const cap = value?.capture ?? value;
	const physW = Number(cap?.physicalWidth ?? cap?.imageWidth);
	const physH = Number(cap?.physicalHeight ?? cap?.imageHeight);
	const imgW = Number(cap?.imageWidth);
	const imgH = Number(cap?.imageHeight);
	const physStr = Number.isFinite(physW) && physW > 0 && Number.isFinite(physH) && physH > 0 ? `${physW}x${physH}` : 'native';
	const imgStr = Number.isFinite(imgW) && imgW > 0 && Number.isFinite(imgH) && imgH > 0 ? `${imgW}x${imgH}` : 'the captured frame';
	return [
		`Frame covers physical screen area (${cap?.originX ?? 0},${cap?.originY ?? 0}) ${physStr} (encoded as ${imgStr} for fast transfer).`,
		'Ruler ticks along the top and left edges are ALREADY real physical screen coordinates — pass those numbers directly to desktop_control / desktop_sequence with no manual scaling.'
	].join(' ');
}

function captureContent(value) {
	const screens = Array.isArray(value.screens) && value.screens.length > 0
		? value.screens.map((screen) => `${screen.primary ? 'primary ' : ''}${screen.device} ${screen.bounds}`).join('; ')
		: 'unknown';
	const cursor = value.cursor === null || value.cursor === undefined
		? 'unavailable'
		: `${value.cursor.x},${value.cursor.y}`;
	const foreground = value.foregroundWindow === null || value.foregroundWindow === undefined
		? 'none'
		: `"${value.foregroundWindow.title}" (${value.foregroundWindow.process}, class ${value.foregroundWindow.class}) at ${value.foregroundWindow.bounds}`;
	const lines = [
		'<screen_capture>',
		`<kind>${value.kind}</kind>`,
		`<image_size>${value.imageWidth}x${value.imageHeight}</image_size>`,
		`<physical_origin>${value.originX},${value.originY}</physical_origin>`,
		`<scale>${value.scale}</scale>`,
		`<screens>${screens}</screens>`,
		`<cursor>${cursor}</cursor>`,
		`<foreground_window>${foreground}</foreground_window>`,
		`<file>${value.path}</file>`
	];
	if (value.frameHash !== undefined) lines.push(`<frame_hash>${value.frameHash}${value.unchanged === true ? ' (unchanged)' : ''}</frame_hash>`);
	if (value.rulers === true) {
		lines.push('<rulers>ticks along the top and left edge, labelled with screen coordinates</rulers>');
	}
	if (value.imageError !== undefined) lines.push(`<image_error>${value.imageError}</image_error>`);
	if (value.imageSkipped !== undefined) lines.push(`<image_skipped>${value.imageSkipped}</image_skipped>`);
	lines.push('</screen_capture>');
	if (value.imageBase64 !== undefined) lines.push(coordinateContract(value));
	else if (value.unchanged === true) lines.push('Nothing changed since the previous frame, so the image and coordinates you already have still apply.');

	const content = [{ type: 'text', text: lines.join('\n') }];
	if (value.imageBase64 !== undefined) {
		content.push({ type: 'image', data: value.imageBase64, mimeType: value.imageMime ?? 'image/jpeg' });
	}
	return content;
}

function controlText(value) {
	const cursor = value.cursor === null || value.cursor === undefined ? 'unknown' : `${value.cursor.x},${value.cursor.y}`;
	const lines = [
		'<desktop_action>',
		`<action>${value.action}</action>`,
		`<cursor>${cursor}</cursor>`,
		`<foreground>${value.foregroundTitle ?? 'unknown'}${value.foregroundProcess === undefined || value.foregroundProcess === null ? '' : ` (${value.foregroundProcess})`}</foreground>`
	];
	if (Array.isArray(value.notes)) for (const note of value.notes) lines.push(`<note>${note}</note>`);
	if (typeof value.controlsWindow === 'string') lines.push(`<controls_window>${value.controlsWindow}</controls_window>`);
	if (typeof value.controlCount === 'number') lines.push(`<control_count>${value.controlCount}</control_count>`);
	if (typeof value.controlTotal === 'number') lines.push(`<control_total>${value.controlTotal}</control_total>`);
	if (typeof value.filteredOut === 'number' && value.filteredOut > 0) lines.push(`<filtered_out>${value.filteredOut}</filtered_out>`);
	if (Array.isArray(value.controls) && value.controls.length > 0) {
		lines.push('<controls>');
		for (const control of value.controls) lines.push(String(control));
		lines.push('</controls>');
	}
	if (value.controlsTruncated === true) lines.push('<controls_truncated>true</controls_truncated>');
	if (Array.isArray(value.windows) && value.windows.length > 0) {
		lines.push('<windows>');
		for (const w of value.windows) {
			const flags = [w.foreground === true ? 'foreground' : '', w.minimized === true ? 'minimized' : ''].filter(Boolean).join(',');
			lines.push(`${w.handle ?? '?'} '${w.title ?? ''}' (${w.process ?? '?'}) @ ${w.bounds ?? '?'}${flags === '' ? '' : ` [${flags}]`}`);
		}
		lines.push('</windows>');
	}
	if (typeof value.windowCount === 'number' && !Array.isArray(value.windows)) lines.push(`<window_count>${value.windowCount}</window_count>`);
	if (typeof value.capturePath === 'string') lines.push(`<capture_file>${value.capturePath}</capture_file>`);
	if (typeof value.captureError === 'string') lines.push(`<capture_error>${value.captureError}</capture_error>`);
	lines.push('</desktop_action>');
	if (value.capture !== undefined && value.capture !== null) lines.push(coordinateContract(value.capture));
	return lines.join('\n');
}

const SEQUENCE_ACTIONS = ['click', 'doubleClick', 'rightClick', 'middleClick', 'move', 'drag', 'scroll', 'type', 'key', 'focus', 'wait'];
const POINTER_ACTIONS = new Set(['click', 'doubleClick', 'rightClick', 'middleClick', 'move', 'scroll']);
const RISKS = ['low', 'medium', 'high'];
const RISK_ORDER = { low: 0, medium: 1, high: 2 };
const STEP_FIELDS = ['x', 'y', 'toX', 'toY', 'amount', 'text', 'key', 'title', 'hwnd', 'button', 'tolerant', 'target', 'includeValues', 'meaningfulOnly'];

function normalizeSequence(args) {
	const raw = Array.isArray(args?.steps) ? args.steps : [];
	if (raw.length === 0) throw new Error('desktop_sequence needs at least one step');
	if (raw.length > config.maxSequenceSteps) {
		throw new Error(`desktop_sequence accepts at most ${config.maxSequenceSteps} steps (got ${raw.length}); split the batch`);
	}
	return raw.map((step, offset) => {
		const position = offset + 1;
		if (step === null || typeof step !== 'object' || Array.isArray(step)) throw new Error(`step ${position} must be an object`);
		const action = step.action;
		if (typeof action !== 'string' || !SEQUENCE_ACTIONS.includes(action)) {
			throw new Error(`step ${position} has an unknown action ${JSON.stringify(action)}; use ${SEQUENCE_ACTIONS.join('/')}`);
		}
		const normalized = { action };
		for (const field of [...STEP_FIELDS, 'ms', 'settleMs', 'risk', 'riskNote']) {
			if (step[field] !== undefined && step[field] !== null) normalized[field] = step[field];
		}
		const hasTarget = Number.isInteger(normalized.target);
		if (POINTER_ACTIONS.has(action) && !hasTarget && (!Number.isInteger(normalized.x) || !Number.isInteger(normalized.y))) {
			throw new Error(`step ${position} (${action}) needs integer x and y (or target control index)`);
		}
		if (action === 'drag' && (!Number.isInteger(normalized.toX) || !Number.isInteger(normalized.toY))) {
			throw new Error(`step ${position} (drag) needs integer toX and toY`);
		}
		if (action === 'type' && typeof normalized.text !== 'string') throw new Error(`step ${position} (type) needs text`);
		if (action === 'key' && typeof normalized.key !== 'string') throw new Error(`step ${position} (key) needs key`);
		if (action === 'focus' && typeof normalized.title !== 'string' && typeof normalized.hwnd !== 'string') {
			throw new Error(`step ${position} (focus) needs a title or an hwnd`);
		}
		if (action === 'wait' && !Number.isInteger(normalized.ms)) throw new Error(`step ${position} (wait) needs integer ms`);
		if (normalized.risk !== undefined && !RISKS.includes(normalized.risk)) {
			throw new Error(`step ${position} risk must be one of ${RISKS.join('/')}`);
		}
		return normalized;
	});
}

function sequenceRisk(steps, declared, confirm) {
	let effective = RISKS.includes(declared) ? declared : 'low';
	const flagged = [];
	for (const [offset, step] of steps.entries()) {
		const stepRisk = step.risk ?? 'low';
		if (RISK_ORDER[stepRisk] > 0) {
			const why = typeof step.riskNote === 'string' && step.riskNote.length > 0 ? ` (${step.riskNote})` : '';
			flagged.push(`#${offset + 1} ${step.action}${why}`);
		}
		if (RISK_ORDER[stepRisk] > RISK_ORDER[effective]) effective = stepRisk;
	}
	if (RISK_ORDER[effective] > 0 && confirm !== true) {
		const parts = flagged.length > 0 ? flagged.join(', ') : 'the batch as a whole';
		throw new Error(
			`desktop_sequence refused before touching the desktop: declared ${effective} risk (${parts}). ` +
			'Explain to the user what it will do, then re-issue with confirm: true after they agree.'
		);
	}
	return effective;
}

function stopRequested(cancelPath) {
	if (typeof cancelPath !== 'string' || cancelPath.length === 0) return false;
	try {
		return readFileSync(cancelPath, 'utf8').trim() === 'stop';
	} catch {
		return false;
	}
}

function abortableWait(ms, signal, cancelPath) {
	return new Promise((resolvePromise, rejectPromise) => {
		let timer;
		let settled = false;
		const finish = (fn, value) => {
			if (settled) return;
			settled = true;
			clearTimeout(timer);
			signal?.removeEventListener('abort', onAbort);
			fn(value);
		};
		const deadline = Date.now() + Math.max(0, ms);
		const tick = () => {
			if (signal?.aborted) {
				finish(rejectPromise, new Error('ag-pilot: the batch was cancelled during a wait'));
				return;
			}
			if (stopRequested(cancelPath)) {
				finish(rejectPromise, Object.assign(new Error('ag-pilot: the person pressed Esc and cancelled this batch'), { cancelled: true }));
				return;
			}
			const left = deadline - Date.now();
			if (left <= 0) {
				finish(resolvePromise);
				return;
			}
			timer = setTimeout(tick, Math.min(100, left));
		};
		const onAbort = () => {
			finish(rejectPromise, Object.assign(new Error('ag-pilot: the batch was cancelled during a wait'), { cancelled: true }));
		};
		signal?.addEventListener('abort', onAbort, { once: true });
		tick();
	});
}

async function runSequenceStep(step, options, cancelPath) {
	const started = Date.now();
	if (step.action === 'wait') {
		await abortableWait(step.ms, options.signal, cancelPath);
		return { action: 'wait', ok: true, ms: Date.now() - started };
	}
	const params = { action: step.action, settleMs: Number.isSafeInteger(step.settleMs) ? step.settleMs : config.stepSettleMs };
	for (const field of STEP_FIELDS) if (step[field] !== undefined) params[field] = step[field];
	const acted = await runAction(params, options, cancelPath);
	const entry = { action: step.action, ok: true, ms: Date.now() - started };
	if (acted.cursor !== undefined) entry.cursor = acted.cursor;
	if (acted.foregroundTitle !== undefined) entry.foregroundTitle = acted.foregroundTitle;
	if (acted.foregroundHwnd !== undefined) entry.foregroundHwnd = acted.foregroundHwnd;
	if (Array.isArray(acted.notes) && acted.notes.length > 0) entry.note = acted.notes.join('; ');
	return entry;
}

function sequenceContent(value) {
	const flags = `${value.risk}${value.confirmed === true ? ', confirmed' : ''}${value.planned === true ? ', dry run' : ''}`;
	const lines = [
		'<desktop_sequence>',
		`<risk>${flags}</risk>`,
		`<steps>${value.executed}/${value.stepCount} executed${value.failed > 0 ? `, ${value.failed} failed` : ''}</steps>`
	];
	for (const step of value.steps ?? []) {
		lines.push(`<step n="${step.index}" action="${step.action}" ok="${step.ok}" ms="${step.ms}">${step.note === undefined ? '' : step.note}</step>`);
	}
	if (value.foregroundTitle !== undefined) {
		lines.push(`<foreground>${value.foregroundTitle}${value.foregroundProcess === undefined || value.foregroundProcess === null ? '' : ` (${value.foregroundProcess})`}</foreground>`);
	}
	if (value.cursor !== undefined && value.cursor !== null) lines.push(`<cursor>${value.cursor.x},${value.cursor.y}</cursor>`);
	if (typeof value.capturePath === 'string') lines.push(`<capture_file>${value.capturePath}</capture_file>`);
	if (typeof value.frameHash === 'string') lines.push(`<frame_hash>${value.frameHash}${value.unchanged === true ? ' (unchanged)' : ''}</frame_hash>`);
	if (typeof value.imageSkipped === 'string') lines.push(`<image_skipped>${value.imageSkipped}</image_skipped>`);
	if (typeof value.captureError === 'string') lines.push(`<capture_error>${value.captureError}</capture_error>`);
	if (typeof value.captureFallback === 'string') lines.push(`<capture_fallback>${value.captureFallback}</capture_fallback>`);
	for (const note of value.notes ?? []) lines.push(`<note>${note}</note>`);
	lines.push('</desktop_sequence>');
	if (value.capture !== undefined && value.capture !== null && value.capture.imageBase64 !== undefined) {
		lines.push(coordinateContract(value.capture));
	}
	const content = [{ type: 'text', text: lines.join('\n') }];
	if (value.capture?.imageBase64 !== undefined) {
		content.push({ type: 'image', data: value.capture.imageBase64, mimeType: value.capture.imageMime ?? 'image/jpeg' });
	}
	return content;
}

const TOOLS = [
	{
		name: 'screen_view',
		description: [
			'Capture the live Windows desktop or a specific window and return the PNG image directly.',
			'Per-monitor DPI aware: coordinates match physical screen pixels, with optional screen-coordinate rulers along the top and left edges.',
			'Deduplicates identical frames via frameHash unless forceImage: true is passed.'
		].join(' '),
		inputSchema: {
			type: 'object',
			properties: {
				screen: { type: 'string', description: "Which monitor: 'primary' (default), 'all', or a 0-based monitor index." },
				window: { type: 'string', description: 'Case-insensitive substring of a window title or process name.' },
				hwnd: { type: 'string', description: 'Window handle ("0x1094C" or decimal).' },
				foreground: { type: 'boolean', description: 'Capture the current foreground window.' },
				region: { type: 'string', description: "Crop in physical pixels as 'x,y,width,height'." },
				includeCursor: { type: 'boolean', description: 'Draw crosshair at pointer (default true).' },
				rulers: { type: 'boolean', description: 'Draw screen-coordinate ruler ticks every 200 px (default true).' },
				fullRes: { type: 'boolean', description: 'Capture full native-resolution lossless PNG instead of fast compressed JPEG (default false).' },
				forceImage: { type: 'boolean', description: 'Return image even if pixel-identical to the previous frame.' }
			}
		}
	},
	{
		name: 'desktop_control',
		description: [
			'Operate the live Windows desktop: move, click, doubleClick, rightClick, middleClick, drag, scroll, type, key, focus, list windows, or inspect UI Automation controls.',
			'Use action "controls" first when an app exposes UI Automation: click by control index via target without guessing pixels.',
			'Coordinates are physical screen pixels matching screen_view. Set capture: true to attach a fresh screenshot after acting (default false).'
		].join(' '),
		inputSchema: {
			type: 'object',
			required: ['action'],
			properties: {
				action: {
					type: 'string',
					enum: ['click', 'doubleClick', 'rightClick', 'middleClick', 'move', 'drag', 'scroll', 'type', 'key', 'focus', 'windows', 'controls'],
					description: 'Desktop action to perform.'
				},
				x: { type: 'integer', description: 'Target x in physical screen pixels.' },
				y: { type: 'integer', description: 'Target y in physical screen pixels.' },
				toX: { type: 'integer', description: 'Drag end x, or nonzero for horizontal scroll.' },
				toY: { type: 'integer', description: 'Drag end y.' },
				text: { type: 'string', description: 'Text to insert for type (pasted atomically).' },
				key: { type: 'string', description: "Key or chord for key action, e.g. 'enter', 'tab', 'esc', 'ctrl+s', 'alt+tab'." },
				amount: { type: 'integer', description: 'Scroll notches; positive up, negative down (default 3).' },
				button: { type: 'string', enum: ['left', 'right', 'middle'], description: 'Mouse button (default left).' },
				title: { type: 'string', description: 'Case-insensitive window title or process substring (for focus, windows, controls).' },
				hwnd: { type: 'string', description: 'Lock input or query to a specific window handle ("0x1094C" or decimal).' },
				tolerant: { type: 'boolean', description: 'focus only: record a note and continue if Windows refuses foreground.' },
				target: { type: 'integer', description: 'Control index from a controls listing of the same window.' },
				includeValues: { type: 'boolean', description: 'controls only: include current values (passwords stay masked).' },
				includeSystem: { type: 'boolean', description: 'windows only: include IME/zero-size helper windows (default false).' },
				meaningfulOnly: { type: 'boolean', description: 'controls only: filter to operable controls (default true).' },
				capture: { type: 'boolean', description: 'Capture a fresh screenshot after acting (default false).' },
				settleMs: { type: 'integer', description: 'Delay in ms before automatic capture (default 750 when capture is true, 0 otherwise).' },
				forceImage: { type: 'boolean', description: 'Attach image even when unchanged.' }
			}
		}
	},
	{
		name: 'desktop_sequence',
		description: [
			'Run a sequence of Windows desktop actions in one round trip (focus, click, type, key, scroll, drag, wait) and optionally capture one frame at the end.',
			'Stops on first error by default. Declare risk honestly: medium/high batches require confirm: true after user approval. dryRun: true validates without executing.'
		].join(' '),
		inputSchema: {
			type: 'object',
			required: ['steps'],
			properties: {
				steps: {
					type: 'array',
					description: 'Ordered step objects: {action, x, y, toX, toY, text, key, title, hwnd, target, amount, button, tolerant, ms, settleMs, risk, riskNote}.',
					items: { type: 'object' }
				},
				risk: { type: 'string', enum: RISKS, description: 'Batch risk level: low (default), medium, or high.' },
				confirm: { type: 'boolean', description: 'Required true for medium/high risk batches after user approval.' },
				dryRun: { type: 'boolean', description: 'Validate steps without touching the desktop.' },
				capture: { type: 'string', enum: ['end', 'none'], description: "Whether to capture after the last step: 'end' (default) or 'none'." },
				target: { type: 'string', enum: ['window', 'screen', 'all'], description: "End capture target: 'window' (default), 'screen', or 'all'." },
				window: { type: 'string', description: 'Override end capture to frame this window title/process.' },
				region: { type: 'string', description: "Crop end capture as 'x,y,width,height'." },
				forceImage: { type: 'boolean', description: 'Attach end frame even if unchanged.' },
				stopOnError: { type: 'boolean', description: 'Stop at first failing step (default true).' },
				settleMs: { type: 'integer', description: 'Delay in ms before end capture (default 750).' }
			}
		}
	}
];

async function handleScreenView(args, signal) {
	warmWorker();
	const options = { signal, timeoutMs: config.timeoutMs };
	const value = await capture({ ...args, forceImage: args.forceImage === true, fullRes: args.fullRes === true }, options);
	return { content: captureContent(value) };
}

async function handleDesktopControl(args, signal) {
	warmWorker();
	const wantsCapture = args.capture === true;
	const explicitSettle = Number.isSafeInteger(args.settleMs);
	const settle = explicitSettle ? args.settleMs : (wantsCapture ? config.settleMs : 0);
	const params = { action: args.action, settleMs: settle };
	for (const field of ['x', 'y', 'toX', 'toY', 'amount', 'text', 'key', 'title', 'hwnd', 'button', 'tolerant', 'target', 'includeValues', 'meaningfulOnly', 'includeSystem']) {
		if (args[field] !== undefined && args[field] !== null) params[field] = args[field];
	}

	const options = { signal, timeoutMs: config.timeoutMs };
	const acted = await runAction(params, options);
	const value = { action: args.action };
	if (typeof acted.controls === 'string') acted.controls = [acted.controls];
	for (const field of ['cursor', 'foregroundTitle', 'foregroundHwnd', 'foregroundClass', 'foregroundProcess', 'notes', 'windowCount', 'windowTotal', 'actedAt', 'controls', 'controlCount', 'controlsTruncated', 'controlsWindow', 'controlTotal', 'filteredOut']) {
		if (acted[field] !== undefined) value[field] = acted[field];
	}
	if (Array.isArray(acted.windows)) {
		value.windows = acted.windows.map((entry) => windowInfoOf(entry)).filter((entry) => entry !== undefined);
	}

	if (wantsCapture) {
		try {
			const frame = await capture({
				includeCursor: true,
				forceImage: args.forceImage === true,
				...(typeof args.hwnd === 'string' && args.hwnd.trim().length > 0 ? { hwnd: args.hwnd.trim() } : {})
			}, options);
			value.capture = frame;
			value.capturePath = frame.path;
			if (frame.frameHash !== undefined) value.frameHash = frame.frameHash;
			if (frame.unchanged !== undefined) value.unchanged = frame.unchanged;
			if (frame.imageSkipped !== undefined) value.imageSkipped = frame.imageSkipped;
			if (frame.imageBase64 === undefined && frame.imageError !== undefined) value.captureError = frame.imageError;
		} catch (error) {
			value.captureError = error instanceof Error ? error.message : String(error);
		}
	}

	const content = [{ type: 'text', text: controlText(value) }];
	if (value.capture?.imageBase64 !== undefined) {
		content.push({ type: 'image', data: value.capture.imageBase64, mimeType: value.capture.imageMime ?? 'image/jpeg' });
	}
	return { content };
}

async function handleDesktopSequence(args, signal) {
	warmWorker();
	const steps = normalizeSequence(args);
	const risk = sequenceRisk(steps, args.risk, args.confirm);
	const confirmed = args.confirm === true;

	if (args.dryRun === true) {
		const dryValue = {
			risk,
			confirmed,
			planned: true,
			stepCount: steps.length,
			executed: 0,
			failed: 0,
			steps: steps.map((step, offset) => ({
				index: offset + 1,
				action: step.action,
				ok: true,
				ms: 0,
				...(step.risk === undefined ? {} : { risk: step.risk }),
				...(typeof step.riskNote === 'string' ? { note: step.riskNote } : {})
			})),
			notes: ['dry run: nothing was executed']
		};
		return { content: sequenceContent(dryValue) };
	}

	const wantsFrame = args.capture !== 'none';
	const options = { signal, timeoutMs: config.timeoutMs };
	const stopOnError = args.stopOnError !== false;
	const results = [];
	let failed = 0;
	const batchCancel = join(scratchDir(), `cancel-${nextToken()}.txt`);
	const batchStarted = Date.now();
	const batchDir = beginTakeover(batchCancel);
	let cancelledByEsc = false;

	try {
		try {
			await waitForTakeoverReady(batchDir, batchCancel, signal);
		} catch (error) {
			if (error?.cancelled === true && (stopRequested(batchCancel) || tookEsc(batchDir, batchStarted))) {
				cancelledByEsc = true;
			} else {
				throw error;
			}
		}
		for (const [offset, step] of steps.entries()) {
			if (cancelledByEsc) break;
			if (signal?.aborted) throw new Error('desktop_sequence: the batch was cancelled');
			if (stopRequested(batchCancel)) {
				cancelledByEsc = true;
				break;
			}
			const stepStarted = Date.now();
			try {
				const entry = await runSequenceStep(step, options, batchCancel);
				results.push({ index: offset + 1, ...entry, ...(step.risk === undefined ? {} : { risk: step.risk }) });
			} catch (error) {
				failed += 1;
				results.push({
					index: offset + 1,
					action: step.action,
					ok: false,
					ms: Date.now() - stepStarted,
					note: error instanceof Error ? error.message : String(error),
					...(step.risk === undefined ? {} : { risk: step.risk })
				});
				if (error?.cancelled === true) {
					cancelledByEsc = true;
					break;
				}
				if (stopOnError) break;
			}
		}
	} finally {
		cancelledByEsc = cancelledByEsc || tookEsc(batchDir, batchStarted);
		endTakeover(batchDir);
		try {
			rmSync(batchCancel, { force: true });
		} catch {
			// Ignore.
		}
	}

	const value = {
		risk,
		confirmed,
		planned: false,
		stepCount: steps.length,
		executed: results.filter((entry) => entry.ok).length,
		failed,
		steps: results,
		actedAt: new Date().toISOString()
	};
	if (cancelledByEsc) value.notes = ['the person pressed Esc; the batch stopped where it was'];
	const lastCursor = [...results].reverse().find((entry) => entry.cursor !== undefined);
	if (lastCursor !== undefined) value.cursor = lastCursor.cursor;
	const lastForeground = [...results].reverse().find((entry) => entry.foregroundTitle !== undefined);
	if (lastForeground !== undefined) {
		value.foregroundTitle = lastForeground.foregroundTitle;
		if (lastForeground.foregroundHwnd !== undefined) value.foregroundHwnd = lastForeground.foregroundHwnd;
	}

	if (wantsFrame) {
		try {
			await abortableWait(Number.isSafeInteger(args.settleMs) ? args.settleMs : config.settleMs, signal);
			const lastHandle = [...results].reverse().find((entry) => entry.foregroundHwnd !== undefined);
			const candidates = [];
			if (typeof args.window === 'string' && args.window.trim().length > 0) candidates.push({ window: args.window.trim() });
			else if (args.target === 'all') candidates.push({ screen: 'all' });
			else if (args.target === 'screen') candidates.push({ screen: 'primary' });
			else {
				if (lastHandle !== undefined) candidates.push({ hwnd: lastHandle.foregroundHwnd });
				if (typeof value.foregroundTitle === 'string' && value.foregroundTitle.length > 0) candidates.push({ window: value.foregroundTitle });
				candidates.push({ foreground: true });
				candidates.push({ screen: 'primary' });
			}
			if (typeof args.region === 'string' && args.region.trim().length > 0) {
				for (const candidate of candidates) candidate.region = args.region.trim();
			}
			let frame;
			let frameError;
			for (const [index, candidate] of candidates.entries()) {
				try {
					frame = await capture({ ...candidate, includeCursor: false, forceImage: args.forceImage === true }, options);
					if (index > 0) {
						const what = candidate.hwnd !== undefined ? `hwnd ${candidate.hwnd}` : candidate.window !== undefined ? 'the last title' : candidate.foreground === true ? 'the foreground window' : 'the screen';
						value.captureFallback = `the batch window could not be framed; this frame is ${what}`;
					}
					break;
				} catch (error) {
					frameError = error;
				}
			}
			if (frame === undefined) throw frameError ?? new Error('no frame was taken');
			value.capture = frame;
			value.capturePath = frame.path;
			if (frame.frameHash !== undefined) value.frameHash = frame.frameHash;
			if (frame.unchanged !== undefined) value.unchanged = frame.unchanged;
			if (frame.imageSkipped !== undefined) value.imageSkipped = frame.imageSkipped;
			if (frame.imageBase64 === undefined && frame.imageError !== undefined) value.captureError = frame.imageError;
		} catch (error) {
			value.captureError = error instanceof Error ? error.message : String(error);
		}
	}

	return { content: sequenceContent(value) };
}

function cleanupSync() {
	if (lingeringShowFile !== null) {
		try { rmSync(lingeringShowFile, { force: true }); } catch { }
	}
	for (const stale of pendingCancels) {
		try { rmSync(stale, { force: true }); } catch { }
	}
}

async function shutdown() {
	cleanupSync();
	await actionWorker.stop();
	process.exit(0);
}

process.once('exit', cleanupSync);
process.once('SIGINT', () => { void shutdown(); });
process.once('SIGTERM', () => { void shutdown(); });

const server = new Server(
	{ name: 'ag-pilot', version: '0.1.0' },
	{ capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (request, extra) => {
	const name = request.params.name;
	const args = request.params.arguments ?? {};
	const signal = extra?.signal;
	try {
		if (name === 'screen_view') return await handleScreenView(args, signal);
		if (name === 'desktop_control') return await handleDesktopControl(args, signal);
		if (name === 'desktop_sequence') return await handleDesktopSequence(args, signal);
		return {
			isError: true,
			content: [{ type: 'text', text: `Unknown tool: ${name}` }]
		};
	} catch (error) {
		return {
			isError: true,
			content: [{ type: 'text', text: error instanceof Error ? error.message : String(error) }]
		};
	}
});

const transport = new StdioServerTransport();
await server.connect(transport);

process.stdin.once('close', () => {
	void shutdown();
});
