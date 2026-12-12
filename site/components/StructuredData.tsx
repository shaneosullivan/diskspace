import {faq} from "@/lib/faq";
import {
  latestRelease,
  platformRequirements,
  releasedPlatforms,
} from "@/lib/releases";
import {
  demoVideoId,
  linuxDownloadsUrl,
  publisherProfiles,
  siteUrl,
} from "@/lib/site";

/// Machine-readable descriptions of the app and the answers below it.
///
/// The application entry is what a search engine needs to show this as software
/// rather than as an article — the platform it runs on, that it costs nothing,
/// and where the current build is. The questions come from the same list the
/// page renders, so the two can never disagree.
export default function StructuredData() {
  const publisher = {
    "@type": "Organization",
    name: "Chofter Apps",
    url: "https://www.chofter.com",
    // The app icon doubles as the maker's mark, and is the logo a search engine
    // shows next to the name. An absolute URL, because structured data is read
    // far from the page it sits on.
    logo: `${siteUrl}/app_icon.png`,
    // The other places this maker is the same maker, so the site, the source
    // and the channel are understood as one entity rather than three.
    sameAs: publisherProfiles,
  };
  const free = {"@type": "Offer", price: "0", priceCurrency: "USD"};

  // One entry per platform that has shipped, rather than one entry describing
  // three applications. A search for the Windows build should be able to match
  // something that names Windows, carries the Windows version number and links
  // to the Windows download.
  const applications = releasedPlatforms().map(platform => {
    const release = latestRelease(platform);
    return {
      "@context": "https://schema.org",
      "@type": "SoftwareApplication",
      name: platform === "windows" ? "Disk Space ++" : "Disk Space",
      applicationCategory: "UtilitiesApplication",
      applicationSubCategory: "Disk usage analyzer",
      operatingSystem: platformRequirements[platform],
      description:
        "A free disk usage analyser. Scans a folder or a whole drive in parallel, " +
        "draws every file in proportion to its size, and shows what arrived " +
        "recently as well as what is large.",
      url: siteUrl,
      downloadUrl:
        platform === "linux"
          ? linuxDownloadsUrl
          : (release?.storeUrl ?? release?.url ?? `${siteUrl}/#download`),
      softwareVersion: release?.version,
      datePublished: release?.date,
      screenshot: `${siteUrl}/og-image.jpg`,
      isAccessibleForFree: true,
      offers: free,
      publisher,
    };
  });

  const site = {
    "@context": "https://schema.org",
    "@type": "WebSite",
    name: "Disk Space",
    url: siteUrl,
    publisher,
  };

  // The demo that plays at the top of the page. Described here so it is eligible
  // for a video result rather than being an opaque iframe. The thumbnail and
  // embed URL are derived from the one video id the player also reads, so the
  // description and the thing it describes stay the same video.
  const video = {
    "@context": "https://schema.org",
    "@type": "VideoObject",
    name: "Disk Space for Mac",
    description:
      "A walkthrough of Disk Space: scanning a drive, the treemap of every " +
      "file drawn by size, and ranking folders by what arrived recently.",
    thumbnailUrl: `https://i.ytimg.com/vi/${demoVideoId}/maxresdefault.jpg`,
    uploadDate: "2026-08-26T00:00:00+00:00",
    contentUrl: `https://www.youtube.com/watch?v=${demoVideoId}`,
    embedUrl: `https://www.youtube-nocookie.com/embed/${demoVideoId}`,
    publisher,
  };

  const questions = {
    "@context": "https://schema.org",
    "@type": "FAQPage",
    mainEntity: faq.map(entry => ({
      "@type": "Question",
      name: entry.question,
      acceptedAnswer: {"@type": "Answer", text: entry.answer},
    })),
  };

  return (
    <>
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{__html: JSON.stringify(site)}}
      />
      {applications.map(application => (
        <script
          key={String(application.operatingSystem)}
          type="application/ld+json"
          dangerouslySetInnerHTML={{__html: JSON.stringify(application)}}
        />
      ))}
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{__html: JSON.stringify(video)}}
      />
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{__html: JSON.stringify(questions)}}
      />
    </>
  );
}
