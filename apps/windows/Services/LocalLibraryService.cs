using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed class LocalLibraryService
{
    public const int MaxRecursionDepth = 64;

    public static readonly string[] SupportedVideoExtensions =
    [
        ".mp4", ".mkv", ".mov", ".m4v", ".avi", ".webm", ".ts", ".m2ts",
    ];

    public static readonly string[] SupportedAudioExtensions =
    [
        ".mp3", ".m4a", ".flac", ".wav", ".aiff", ".m4b", ".aac", ".ogg", ".opus",
    ];

    public static readonly string[] AllSupportedMediaExtensions =
    [
        .. SupportedVideoExtensions,
        .. SupportedAudioExtensions,
    ];

    private static readonly HashSet<string> SupportedExtensions = new(AllSupportedMediaExtensions, StringComparer.OrdinalIgnoreCase);

    private static readonly string[] PosterCandidates = ["poster.jpg", "poster.png", "folder.jpg", "cover.jpg", "cover.png"];

    private readonly CoreKernelService _kernel;
    private readonly AppPreferencesStore _prefs;

    public LocalLibraryService(CoreKernelService kernel, AppPreferencesStore prefs)
    {
        _kernel = kernel;
        _prefs = prefs;
    }

    public static IEnumerable<string> EnumerateMediaFilesCycleSafe(string rootFolder, int maxDepth = MaxRecursionDepth)
    {
        if (string.IsNullOrWhiteSpace(rootFolder) || !Directory.Exists(rootFolder))
        {
            yield break;
        }

        string normalizedRoot;
        try
        {
            normalizedRoot = Path.GetFullPath(rootFolder);
        }
        catch
        {
            yield break;
        }

        var enumOptions = new EnumerationOptions
        {
            RecurseSubdirectories = false,
            IgnoreInaccessible = true,
            AttributesToSkip = FileAttributes.Hidden | FileAttributes.System,
        };

        var visitedDirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var stack = new Stack<(string Dir, int Depth)>();
        visitedDirs.Add(normalizedRoot);
        stack.Push((normalizedRoot, 0));

        while (stack.Count > 0)
        {
            var (currentDir, depth) = stack.Pop();
            IEnumerator<string>? fileEnum = null;
            try
            {
                try
                {
                    fileEnum = Directory.EnumerateFiles(currentDir, "*", enumOptions).GetEnumerator();
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                {
                    fileEnum = null;
                }

                while (fileEnum is not null)
                {
                    string file;
                    try
                    {
                        if (!fileEnum.MoveNext())
                        {
                            break;
                        }
                        file = fileEnum.Current;
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                    {
                        break;
                    }

                    string ext;
                    try
                    {
                        ext = Path.GetExtension(file);
                    }
                    catch
                    {
                        continue;
                    }
                    if (SupportedExtensions.Contains(ext))
                    {
                        yield return file;
                    }
                }
            }
            finally
            {
                fileEnum?.Dispose();
            }

            if (depth >= maxDepth)
            {
                continue;
            }

            IEnumerator<string>? dirEnum = null;
            try
            {
                try
                {
                    dirEnum = Directory.EnumerateDirectories(currentDir, "*", enumOptions).GetEnumerator();
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                {
                    dirEnum = null;
                }

                while (dirEnum is not null)
                {
                    string subDir;
                    try
                    {
                        if (!dirEnum.MoveNext())
                        {
                            break;
                        }
                        subDir = dirEnum.Current;
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                    {
                        break;
                    }

                    try
                    {
                        var dirInfo = new DirectoryInfo(subDir);
                        if ((dirInfo.Attributes & FileAttributes.ReparsePoint) != 0)
                        {
                            continue;
                        }
                        string normalizedSub = Path.GetFullPath(subDir);
                        if (visitedDirs.Add(normalizedSub))
                        {
                            stack.Push((normalizedSub, depth + 1));
                        }
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                    {
                        continue;
                    }
                }
            }
            finally
            {
                dirEnum?.Dispose();
            }
        }
    }

    public static string BuildPinSubjectKey(string filePath)
    {
        try
        {
            return $"file:{Path.GetFullPath(filePath).ToLowerInvariant()}";
        }
        catch
        {
            return $"file:{filePath.Trim().ToLowerInvariant()}";
        }
    }

    public static LocalMediaItem? ResolveSelectionByFilePath(IReadOnlyList<LocalMediaItem> items, string? previousFilePath)
    {
        if (items.Count == 0)
        {
            return null;
        }
        if (!string.IsNullOrWhiteSpace(previousFilePath))
        {
            for (int i = 0; i < items.Count; i++)
            {
                if (string.Equals(items[i].FilePath, previousFilePath, StringComparison.OrdinalIgnoreCase))
                {
                    return items[i];
                }
            }
        }
        return items[0];
    }

    public List<LocalMediaItem> ScanFolders(IReadOnlyList<string>? extraHiddenFolders = null) =>
        ScanFolderList(_prefs.Current.LibraryFolders.ToList(), extraHiddenFolders);

    public List<LocalMediaItem> ScanDirectory(string directory, IReadOnlyList<string>? extraHiddenFolders = null) =>
        string.IsNullOrWhiteSpace(directory) ? [] : ScanFolderList([directory], extraHiddenFolders);

    private List<LocalMediaItem> ScanFolderList(IReadOnlyList<string> folders, IReadOnlyList<string>? extraHiddenFolders = null)
    {
        var items = new List<LocalMediaItem>();
        if (!_kernel.IsAvailable)
        {
            return items;
        }

        var combinedHiddenFolders = _prefs.Current.HiddenFolders
            .Concat(extraHiddenFolders ?? [])
            .Where(p => !string.IsNullOrWhiteSpace(p))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToList();

        bool hasImdbDb = File.Exists(_prefs.ImdbDatabasePath);
        string? ratingsCacheHandle = null;
        if (File.Exists(_prefs.RatingsCachePath))
        {
            try
            {
                var opened = _kernel.OpenRatingsCache(_prefs.RatingsCachePath);
                if (!string.IsNullOrWhiteSpace(opened.HandleId))
                {
                    ratingsCacheHandle = opened.HandleId;
                }
            }
            catch
            {
                ratingsCacheHandle = null;
            }
        }

        try
        {
            var seenPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            foreach (string folder in folders)
            {
                if (!Directory.Exists(folder))
                {
                    continue;
                }

                foreach (string file in EnumerateMediaFilesCycleSafe(folder, MaxRecursionDepth))
                {
                    string normalizedFile;
                    try
                    {
                        normalizedFile = Path.GetFullPath(file);
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
                    {
                        continue;
                    }

                    if (!seenPaths.Add(normalizedFile))
                    {
                        continue;
                    }

                    if (combinedHiddenFolders.Count > 0
                        && _kernel.IsPathHidden(normalizedFile, combinedHiddenFolders).Hidden)
                    {
                        continue;
                    }

                    var parsed = _kernel.ParseMediaFilename(normalizedFile);
                    string? dir = Path.GetDirectoryName(normalizedFile);
                    string stem = Path.GetFileNameWithoutExtension(normalizedFile);
                    string? nfoPath = FindSidecarNfo(dir, stem);
                    NFOMetadata? nfo = null;
                    if (nfoPath is not null)
                    {
                        try
                        {
                            nfo = _kernel.ParseNFO(File.ReadAllText(nfoPath));
                        }
                        catch
                        {
                            nfo = null;
                        }
                    }

                    string? showDir = null;
                    string? showTitle = null;
                    if (parsed.Kind == "episode")
                    {
                        showDir = LibraryGroupingHelper.ResolveShowDirectory(normalizedFile);
                        string? tvShowNfoTitle = null;
                        if (!string.IsNullOrEmpty(showDir))
                        {
                            string tvShowNfoPath = Path.Combine(showDir, "tvshow.nfo");
                            if (File.Exists(tvShowNfoPath))
                            {
                                try
                                {
                                    tvShowNfoTitle = _kernel.ParseNFO(File.ReadAllText(tvShowNfoPath)).Title?.Trim();
                                }
                                catch
                                {
                                    tvShowNfoTitle = null;
                                }
                            }
                        }
                        string? nfoShowTitle = string.Equals(nfo?.RootKind, "tvshow", StringComparison.OrdinalIgnoreCase)
                            ? nfo?.Title?.Trim()
                            : null;
                        showTitle = !string.IsNullOrWhiteSpace(tvShowNfoTitle)
                            ? tvShowNfoTitle
                            : (!string.IsNullOrWhiteSpace(nfoShowTitle)
                                ? nfoShowTitle
                                : (!string.IsNullOrWhiteSpace(parsed.Title)
                                    ? parsed.Title.Trim()
                                    : Path.GetFileName(showDir ?? dir ?? string.Empty)));
                    }

                    UserPinRecord? pin = null;
                    if (ratingsCacheHandle is not null)
                    {
                        try
                        {
                            pin = _kernel.GetPin(ratingsCacheHandle, BuildPinSubjectKey(normalizedFile));
                        }
                        catch
                        {
                            pin = null;
                        }
                    }

                    string? effectiveImdbId = !string.IsNullOrWhiteSpace(pin?.ImdbId) ? pin!.ImdbId : nfo?.ImdbID;
                    long? effectiveTmdbId = pin?.TmdbId ?? nfo?.TmdbID;

                    double? imdbRating = null;
                    long? imdbVotes = null;
                    if (hasImdbDb && !string.IsNullOrWhiteSpace(effectiveImdbId))
                    {
                        try
                        {
                            var lookup = _kernel.LookupIMDbRating(_prefs.ImdbDatabasePath, effectiveImdbId);
                            if (lookup.Found && lookup.Record is not null)
                            {
                                imdbRating = lookup.Record.Rating;
                                imdbVotes = lookup.Record.Votes;
                            }
                        }
                        catch
                        {
                            // Leave rating null if DB read fails.
                        }
                    }

                    var info = new FileInfo(normalizedFile);
                    string? epTitle = parsed.EpisodeTitle;
                    if (parsed.Kind == "episode"
                        && string.Equals(nfo?.RootKind, "episodedetails", StringComparison.OrdinalIgnoreCase)
                        && !string.IsNullOrWhiteSpace(nfo?.Title))
                    {
                        epTitle = nfo.Title!.Trim();
                    }
                    items.Add(new LocalMediaItem
                    {
                        FilePath = normalizedFile,
                        FileName = info.Name,
                        DisplayTitle = parsed.Kind == "episode" && !string.IsNullOrWhiteSpace(showTitle)
                            ? showTitle!
                            : (!string.IsNullOrWhiteSpace(nfo?.Title) ? nfo.Title! : parsed.Title),
                        ShowTitle = showTitle,
                        ShowDirectory = showDir,
                        Kind = parsed.Kind,
                        Year = nfo?.Year ?? parsed.Year,
                        Season = nfo?.Season ?? parsed.Season,
                        Episode = nfo?.Episode ?? parsed.Episode,
                        EpisodeTitle = epTitle,
                        Plot = nfo?.Plot,
                        ImdbId = effectiveImdbId,
                        TmdbId = effectiveTmdbId,
                        ImdbRating = imdbRating,
                        ImdbVotes = imdbVotes,
                        PosterPath = FindSidecarPoster(dir, stem),
                        NfoPath = nfoPath,
                        Genres = nfo?.Genres ?? [],
                        SourceTags = parsed.SourceTags,
                        Cast = nfo?.Cast ?? [],
                        FileSizeBytes = info.Exists ? info.Length : 0,
                        ModifiedAt = info.Exists ? info.LastWriteTimeUtc : DateTimeOffset.UtcNow,
                    });
                }
            }
        }
        finally
        {
            if (ratingsCacheHandle is not null)
            {
                try { _kernel.CloseRatingsCache(ratingsCacheHandle); } catch { }
            }
        }

        return items
            .OrderByDescending(i => i.ModifiedAt)
            .ThenBy(i => i.DisplayTitle, StringComparer.OrdinalIgnoreCase)
            .ToList();
    }

    private static string? FindSidecarNfo(string? dir, string stem)
    {
        if (string.IsNullOrEmpty(dir))
        {
            return null;
        }
        string[] candidates =
        [
            Path.Combine(dir, stem + ".nfo"),
            Path.Combine(dir, "movie.nfo"),
            Path.Combine(dir, "tvshow.nfo"),
        ];
        return candidates.FirstOrDefault(File.Exists);
    }

    public static string? FindSidecarPosterForMedia(string? mediaPath)
    {
        if (string.IsNullOrWhiteSpace(mediaPath))
        {
            return null;
        }
        try
        {
            string full = Path.GetFullPath(mediaPath.Trim());
            return FindSidecarPoster(Path.GetDirectoryName(full), Path.GetFileNameWithoutExtension(full));
        }
        catch
        {
            return null;
        }
    }

    private static string? FindSidecarPoster(string? dir, string stem)
    {
        if (string.IsNullOrEmpty(dir))
        {
            return null;
        }
        string stemPoster = Path.Combine(dir, stem + "-poster.jpg");
        if (File.Exists(stemPoster))
        {
            return stemPoster;
        }
        foreach (string name in PosterCandidates)
        {
            string candidate = Path.Combine(dir, name);
            if (File.Exists(candidate))
            {
                return candidate;
            }
        }
        return null;
    }
}
