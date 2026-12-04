import "dotenv/config";

import fs from "node:fs";
import http from "node:http";
import https from "node:https";
import express from "express";
import cors from "cors";

import { download as downloadYouTube } from "./platforms/youtube.js";
import { download as downloadX } from "./platforms/x.js";
import { download as downloadInstagram } from "./platforms/instagram.js";
import { DOWNLOAD_DIR } from "./downloader.js";

const PORT = Number(process.env.PORT) || 8000;
const HTTP_PORT = Number(process.env.HTTP_PORT) || 80;
const HTTPS_PORT = Number(process.env.HTTPS_PORT) || 443;

// Setting both paths enables production mode: HTTPS serves the app and HTTP
// redirects to it. Without them this stays a plain HTTP dev server on PORT.
const TLS_KEY = process.env.TLS_KEY;
const TLS_CERT = process.env.TLS_CERT;
const tlsEnabled = Boolean(TLS_KEY && TLS_CERT);
const HOST = process.env.HOST || (tlsEnabled ? "0.0.0.0" : "127.0.0.1");
const PUBLIC_HOST = process.env.PUBLIC_HOST;

const app = express();

app.use(cors({ origin: "*" }));
app.use(express.json({ limit: "10kb" }));

// Serves downloaded files at /downloads/<fileName> as attachments. express.static
// handles byte-range requests (video seeking) by default.
app.use("/downloads", express.static(DOWNLOAD_DIR, {
    maxAge: "1h",
    setHeaders(res) {
        res.setHeader("Accept-Ranges", "bytes");
        res.setHeader("Content-Disposition", "attachment");
    },
}));

function createDownloadRoute(downloadFn) {
    return async (req, res) => {
        console.log("download request recived for :" + req.body.url)
        const rawUrl = req.body.url;

        try {
            const fileName = await downloadFn(rawUrl);

            return res.json({
                message: "success",
                fileName
            });
        } catch (error) {
            // execFile puts yt-dlp's output in stderr; error.message only holds
            // the command line, which hides the real reason for the failure.
            const detail = error.stderr?.trim() || error.message;
            console.error("Download failed:", detail);

            const status = Number.isInteger(error.status) ? error.status : 500;

            return res.status(status).json({ "error": "error downloading the video" });
        }
    };
}

app.post("/yt", createDownloadRoute(downloadYouTube));
app.post("/x", createDownloadRoute(downloadX));
app.post("/insta", createDownloadRoute(downloadInstagram));

if (tlsEnabled) {
    const credentials = {
        key: fs.readFileSync(TLS_KEY),
        cert: fs.readFileSync(TLS_CERT),
        minVersion: "TLSv1.2",
    };

    const httpsServer = https.createServer(credentials, app);

    // certbot renews the files in place; Node loads them once at startup, so
    // reload the secure context on SIGHUP instead of restarting the process.
    process.on("SIGHUP", () => {
        try {
            httpsServer.setSecureContext({
                key: fs.readFileSync(TLS_KEY),
                cert: fs.readFileSync(TLS_CERT),
            });
            console.log("TLS certificate reloaded");
        } catch (error) {
            console.error("TLS reload failed:", error.message);
        }
    });

    httpsServer.listen(HTTPS_PORT, HOST, () => {
        console.log(`HTTPS server: https://${HOST}:${HTTPS_PORT}`);
    });

    const portSuffix = HTTPS_PORT === 443 ? "" : `:${HTTPS_PORT}`;
    http.createServer((req, res) => {
        const hostname = PUBLIC_HOST || (req.headers.host || "").split(":")[0] || "localhost";
        res.writeHead(301, {
            Location: `https://${hostname}${portSuffix}${req.url}`,
            "Cache-Control": "no-store",
        });
        res.end();
    }).listen(HTTP_PORT, HOST, () => {
        console.log(`HTTP redirect: http://${HOST}:${HTTP_PORT} -> https`);
    });
} else {
    http.createServer(app).listen(PORT, HOST, () => {
        console.log(`Server: http://${HOST}:${PORT}`);
    });
}

console.log(`Downloads: ${DOWNLOAD_DIR}`);

export default app;
