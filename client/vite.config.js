import { defineConfig } from "vite";

// The build goes into the server's wwwroot, which ASP.NET serves on the same origin as the API.
export default defineConfig({
  build: {
    outDir: "../server/wwwroot",
    emptyOutDir: true,
  },
  server: {
    port: 3000,
  },
});
