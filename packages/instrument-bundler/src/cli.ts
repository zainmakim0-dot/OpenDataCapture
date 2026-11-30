#!/usr/bin/env tsx

import * as fs from 'node:fs';
import * as path from 'node:path';

import { Command, InvalidArgumentError } from '@commander-js/extra-typings';
import { glob } from 'glob';

import { name, version } from '../package.json';
import { bundle } from './bundle.js';
import { inferLoader } from './utils.js';

import type { BundlerInput } from './schemas.js';

const program = new Command()
  .name(name)
  .version(version)
  .allowExcessArguments(false)
  .argument('<target>', 'the directory to search for instruments', (path: string) => {
    if (!fs.existsSync(path)) {
      throw new InvalidArgumentError('Directory does not exist');
    } else if (!fs.lstatSync(path).isDirectory()) {
      throw new InvalidArgumentError('Not a directory');
    }
    return path;
  })
  .requiredOption('--outdir <path>', 'path to output directory')
  .option('--clean', 'delete the output directory before build')
  .option('--declaration', 'emit typescript declarations')
  .option('--raw', 'output raw bundle rather than as default export string')
  .option('--no-minify', 'disable minification')
  .option('--verbose', 'enable verbose mode');
program.parse();

const options = program.opts();

const logger = Object.create(console) as Console & { verbose: (message: string) => void };
logger.verbose = (message: string) => {
  if (options.verbose) {
    // eslint-disable-next-line no-console -- verbose output is the CLI printing to the terminal
    console.log(message);
  }
};

let inputBase = program.processedArgs[0];
if (!path.isAbsolute(inputBase)) {
  inputBase = path.resolve(process.cwd(), inputBase);
}
logger.verbose(`Resolved input base: ${inputBase}`);

let outputBase = options.outdir;
if (!path.isAbsolute(outputBase)) {
  outputBase = path.resolve(process.cwd(), outputBase);
}
logger.verbose(`Resolved output base: ${outputBase}`);

if (options.clean) {
  logger.verbose(`Removing directory: ${outputBase}`);
  await fs.promises.rm(outputBase, { force: true, recursive: true });
}

// A path is passed as `cwd` and never written into a pattern, where glob would read its `[`, `{`, `*`
// and `?` as magic and, on Windows, its `\` as an escape. The leading `./` is load-bearing: glob's `**`
// follows one symbolic link unless it is the first item in the pattern, where it follows none.
const indexFiles = await glob('./**/*/index.{js,jsx,ts,tsx}', { cwd: inputBase });

const relativeTargetDirs = Array.from(new Set(indexFiles.map((filename) => path.dirname(filename))));

for (const relativeTargetDir of relativeTargetDirs) {
  const targetDir = path.join(inputBase, relativeTargetDir);
  logger.verbose(`Searching for entry in target directory: ${targetDir}`);
  const inputNames = await glob('*', { cwd: targetDir });

  const inputs: BundlerInput[] = await Promise.all(
    inputNames.map(async (inputName) => {
      const loader = inferLoader(inputName);
      return {
        content: await fs.promises.readFile(path.join(targetDir, inputName), loader === 'dataurl' ? null : 'utf-8'),
        name: inputName
      };
    })
  );

  logger.verbose(`Found input files: ${inputs.map((input) => `'${input.name}'`).join(', ')}`);

  const outputBundlePath = path.join(outputBase, `${relativeTargetDir}.js`);
  const outputDir = path.dirname(outputBundlePath);

  if (!fs.existsSync(outputDir)) {
    logger.verbose(`Creating directory: ${outputDir}`);
    await fs.promises.mkdir(outputDir, { recursive: true });
  }

  logger.verbose('Generating bundle...');

  const output = await bundle({ inputs, minify: options.minify });

  logger.verbose(`Writing output bundle to file: ${outputBundlePath}`);

  if (options.raw) {
    await fs.promises.writeFile(outputBundlePath, output, 'utf-8');
  } else {
    await fs.promises.writeFile(outputBundlePath, `export default ${JSON.stringify(output)}`, 'utf-8');
  }

  if (options.declaration) {
    const declarationOutfile = outputBundlePath.replace(/\.js$/i, '.d.ts');
    const declarationContent = ['declare const bundle: string;', 'export default bundle;', ''].join('\n');
    logger.verbose(`Writing output declaration file: ${declarationOutfile}`);
    await fs.promises.writeFile(declarationOutfile, declarationContent, 'utf-8');
  }
}

logger.log('Done!');
