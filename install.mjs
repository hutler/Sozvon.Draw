import { spawnSync } from "node:child_process";
import { existsSync, realpathSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const base = "70ad745fe8fb0780c3522b68376e90c8c510f3a3";
const source = "https://github.com/ufna/sozvon.git";
const patch = fileURLToPath(new URL("./sozvon-draw.patch", import.meta.url));
const [mode, path, ...extra] = process.argv.slice(2);
if (!["install", "check", "apply", "revert"].includes(mode) || !path || extra.length) {
	console.error("Usage: node install.mjs install|check|apply|revert <Sozvon directory>");
	process.exit(2);
}
const dir = resolve(path);

function git(args, probe = false) {
	const result = spawnSync("git", args, { encoding: "utf8", windowsHide: true });
	if (result.error) throw result.error;
	if (probe) return result.status === 0;
	if (result.status !== 0) {
		console.error(result.stderr || "Git command failed");
		process.exit(1);
	}
	return result.stdout.trim();
}
function stop(message) {
	console.error(message);
	process.exit(1);
}

if (mode === "install") {
	if (existsSync(dir)) stop("Target exists. Use check/apply or choose a new directory.");
	git(["clone", "--no-checkout", source, dir]);
	git(["-C", dir, "checkout", "--detach", base]);
}
const inRepo = ["-C", dir];
if (realpathSync(git([...inRepo, "rev-parse", "--show-toplevel"])) !== realpathSync(dir)) {
	stop("Pass the root of the Sozvon checkout.");
}
const head = git([...inRepo, "rev-parse", "HEAD"]);
if (head !== base) stop(`Expected Sozvon ${base}, found ${head}. Use install in a separate directory.`);
const apply = [...inRepo, "apply", "--whitespace=error"];
const original = git([...apply, "--check", patch], true);
const patched = git([...apply, "--reverse", "--check", patch], true);
if (original === patched) stop("Patch conflict or incomplete changes. No files written. Inspect git status.");
if (mode === "check") {
	console.log(patched ? "Sozvon.Draw is already applied." : "Compatible clean patch target.");
} else if (mode === "revert") {
	if (patched) git([...apply, "--reverse", patch]);
	console.log("Sozvon.Draw is absent. Rebuild the client before deploying.");
} else {
	if (original) git([...apply, patch]);
	if (!git([...apply, "--reverse", "--check", patch], true)) stop("Verification failed.");
	console.log(`Sozvon.Draw applied and verified in ${dir}. Build the client or Docker image next.`);
}
