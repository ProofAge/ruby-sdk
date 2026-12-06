#!/usr/bin/env node
// A forward proxy that counts what passes through it: plain HTTP requests (absolute-form
// request lines) and CONNECT tunnels. Every proxied request prints "PROXIED <line>".
//   node counting-proxy.mjs <port>
import { createServer, request } from 'node:http';
import { connect } from 'node:net';

const server = createServer((req, res) => {
  const target = new URL(req.url);
  const host = target.hostname === 'host.docker.internal' ? '127.0.0.1' : target.hostname; // the proxy runs on the host
  console.log(`PROXIED ${req.method} ${req.url}`);
  const upstream = request({ host, port: target.port || 80, path: target.pathname + target.search, method: req.method, headers: req.headers }, (up) => {
    res.writeHead(up.statusCode, up.headers);
    up.pipe(res);
  });
  upstream.on('error', () => { res.writeHead(502); res.end(); });
  req.pipe(upstream);
});

server.on('connect', (req, clientSocket, head) => {
  const [name, port] = req.url.split(':');
  const host = name === 'host.docker.internal' ? '127.0.0.1' : name;
  console.log(`PROXIED CONNECT ${req.url}`);
  const upstream = connect(Number(port), host, () => {
    clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
    upstream.write(head);
    upstream.pipe(clientSocket);
    clientSocket.pipe(upstream);
  });
  upstream.on('error', () => clientSocket.end());
  clientSocket.on('error', () => upstream.destroy());
});

server.listen(Number(process.argv[2]), '0.0.0.0', () => console.log(`listening ${process.argv[2]}`));
