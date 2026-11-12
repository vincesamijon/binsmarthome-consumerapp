import "jsr:@supabase/functions-js/edge-runtime.d.ts";

Deno.serve(async (request: Request) => {
  const requestUrl = new URL(request.url);
  const result = requestUrl.searchParams.get("result") === "cancel" ? "cancel" : "success";
  const requestedReturnUrl = requestUrl.searchParams.get("return_to");
  const configuredWebReturnUrl = Deno.env.get("PAYMONGO_WEB_RETURN_URL")?.trim();
  let webReturnUrl: URL | null = null;

  if (configuredWebReturnUrl) {
    try {
      const configuredUrl = new URL(configuredWebReturnUrl);
      if (configuredUrl.protocol === "https:") webReturnUrl = configuredUrl;
    } catch {
      webReturnUrl = null;
    }
  } else if (requestedReturnUrl) {
    try {
      const requestedUrl = new URL(requestedReturnUrl);
      if (
        requestedUrl.protocol === "http:" &&
        ["localhost", "127.0.0.1", "[::1]"].includes(requestedUrl.hostname)
      ) {
        webReturnUrl = requestedUrl;
      }
    } catch {
      webReturnUrl = null;
    }
  }

  if (webReturnUrl) {
    webReturnUrl.searchParams.set("payment_result", result);
    return new Response(null, {
      status: 302,
      headers: {
        "Location": webReturnUrl.toString(),
        "Cache-Control": "no-store",
      },
    });
  }

  const appUrl = `appliancesuser://payment/${result}`;

  return new Response(null, {
    status: 302,
    headers: {
      "Location": appUrl,
      "Cache-Control": "no-store",
    },
  });
});
