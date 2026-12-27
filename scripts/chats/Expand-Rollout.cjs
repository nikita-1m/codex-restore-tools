const fs = require('node:fs');
const zlib = require('node:zlib');
const { pipeline } = require('node:stream/promises');

async function expand(source, destination) {
    if (!zlib.createZstdDecompress) {
        throw new Error('This Node.js runtime lacks Zstandard support. Use Node 24 or newer.');
    }
    await pipeline(
        fs.createReadStream(source),
        zlib.createZstdDecompress(),
        fs.createWriteStream(destination, { flags: 'wx' })
    );
}

expand(process.argv[2], process.argv[3]).catch(error => {
    console.log(error.message);
    process.exitCode = 1;
});
