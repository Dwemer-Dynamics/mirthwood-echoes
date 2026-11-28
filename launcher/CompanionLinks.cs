using Microsoft.Web.WebView2.Core;

internal static class CompanionLinks
{
    internal const string PloofyKeyUrl = "https://ploofy.ai/portal?join=1";

    internal static void Attach(CoreWebView2 browser, string address, Func<bool> active, Action<string> openExternal)
    {
        browser.NewWindowRequested += (_, request) => request.Handled = true;
        browser.WebMessageReceived += (_, message) =>
        {
            if (active() && message.Source == browser.Source && message.Source.StartsWith(address, StringComparison.Ordinal)
                && message.WebMessageAsJson == "\"openPloofyKey\"")
                openExternal(PloofyKeyUrl);
        };
    }
}
