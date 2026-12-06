#!/usr/bin/env node
// A TLS front for the stand-in: terminates TLS and pipes the bytes to the stand-in's plain port.
//   node tls-front.mjs <port> <upstream port> <cert.pem> <key.pem>
import { readFileSync } from 'node:fs';
import { connect } from 'node:net';
import { createServer } from 'node:tls';

const [port, upstreamPort, cert, key] = process.argv.slice(2);
const server = createServer({ cert: readFileSync(cert), key: readFileSync(key) }, (socket) => {
  const upstream = connect(Number(upstreamPort), '127.0.0.1');
  socket.pipe(upstream);
  upstream.pipe(socket);
  const close = () => { socket.destroy(); upstream.destroy(); };
  socket.on('error', close);
  upstream.on('error', close);
  socket.on('close', () => upstream.destroy());
  upstream.on('close', () => socket.destroy());
});
server.listen(Number(port), '0.0.0.0', () => console.log(`listening ${port}`));
