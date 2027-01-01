# Repository importance

A library with few stars can appear in thousands of dependency files, while an application installed through a Linux distribution may appear in none. That's why we consider distribution maintainers' packaging decisions as well as package usage and stars.

We use snapshots of public repositories from [Repos](https://github.com/ecosyste-ms/repos) and active packages from [Packages](https://github.com/ecosyste-ms/packages). Forks qualify on the same terms as other repositories because a published fork can have users of its own.

## Critical and interesting repositories

We classify a repository as **critical** if it meets any of the following conditions.

- [Packages](https://github.com/ecosyste-ms/packages) marks one of its packages as [critical](https://github.com/ecosyste-ms/packages/blob/main/docs/critical.md).
- One of its packages ranks in the top 1% for usage in its registry, subject to the Go exception below.
- Two or more distribution families ship the project.
- A distribution ships the project and the repository has high attention.

Every critical repository is **interesting**, as is any project shipped by a distribution we count. A repository also qualifies through high attention or at least 11 stars. For a package, either a top 10% usage ranking in its registry or 1,000 dependent repositories is enough.

Related distributions often share packaging work, so we count Debian, Ubuntu and Kali as one family. We use the upstream repository ID to credit the project rather than the repository containing the packaging files. For numbered releases, we generally count only those with a known support end date that hasn't passed.

## How we compare stars across forges

We use stars to measure **attention** because star counts tend to track traffic to repository pages. People sometimes star projects as bookmarks, and many use software daily without ever visiting its repository. We don't infer usage or popularity from star counts.

A single star cutoff would favour GitHub and exclude entire communities on smaller forges. In the 24 December 2026 snapshot, the top 1% started at 188 stars on GitHub and 34 on GitLab.com. On Debian's Salsa, the cutoff was 11 stars. Even the most-starred project on Salsa, with 85 stars, fell well short of GitHub's cutoff.

We rank each host separately once **500 repositories on that host** have at least one star. Below that threshold, we group hosts by forge software. Small GitLab instances share a ranking with one another, separate from GitLab.com. Small Forgejo instances have their own shared ranking.

A repository has **high attention** if fewer than 1% of the starred repositories in its group have more stars. This includes all repositories tied at the cutoff. On Inria's GitLab instance, 9 stars were enough in the December snapshot, so a project could qualify as interesting below the usual 11-star threshold. Repositories without stars have no attention percentile.

## Package usage

We compare each package with others in the same registry. We average the available percentiles for downloads, dependent repositories, dependent packages and Docker downloads. At least two measures must have both a positive count and a ranking. If a repository publishes several packages, we use the best qualifying average.

A single organisation can account for dozens of repositories that depend on a Go module. For example, `team/app` and `team/library` share a namespace on the same host. If only repositories under `team/` use the library, it can remain interesting without qualifying as critical.

When Go usage alone would make a repository critical, we check all its active Go modules for dependents outside the namespace. We exclude forks and archived repositories from this check. If the dependent counts disagree or we can't identify a dependent's namespace, we keep the original classification.

## List order

We rank the repositories in the list separately by attention, package usage and the number of distribution families that ship them. If no package ranks in its registry's top 10% for usage, we use the rank by dependent repositories instead, provided at least one package has 100 or more dependent repositories.

Each available rank contributes `1 / (1000 + position)` to the list score, with half that weight for distribution coverage. Tied repositories share the average position, so a tie for second and third counts as 2.5 for both. We sort by total score and break ties by global rank, then repository ID. The API filters preserve this order.

## The global top 1%

We rank all public repositories in the snapshot using the score below. Several packages from the same project may share users, so we take the largest dependent repository count for any one package.

```text
(stars + 1) × (dependent repositories + 1)
```

Adding one to each count lets a project score on either measure alone. A project with 99 stars and no recorded dependents scores 100, tying one with 9 stars and 9 dependents. We include every tie at the cutoff, so the list can contain slightly more than 1% of repositories.

Stars alone can put a project in the global top 1%. Distribution coverage doesn't enter the score, so an application shipped by two distribution families can be critical even with a score of 1.

## How the metrics may change

An application can become critical the day we start indexing a second distribution family, even if both families have shipped it for years. A repository can also drop out of the top 1% on its host without losing a single star if other projects gain enough stars to move the cutoff.

For applications installed outside package managers, we could count downloads of installers and binaries attached to releases. A library bundled in a single Docker image can show up in millions of pulls. Software bills of materials would let us count how many distinct images include that library.

To see which repositories release downloads would add, run the read-only comparison below. It leaves the ranking unchanged.

```shell
bundle exec rake releases:compare_downloads > release-downloads.json
```

A full scan can take hours. Set `AFTER_ID` and `UNTIL_ID` to try a range of repository IDs first. `LIMIT` sets the length of each list and defaults to 100.

The task covers public GitHub repositories. It adds up the latest count for each asset ID, leaving out draft releases.

A download total is higher than the number of installations, because an updater may fetch `version.txt` every time an application starts and one installation can download several files. The report ranks repositories a second time on the files left after removing checksums, signatures and update manifests, and `largest_asset_per_release` counts the single most downloaded of those files in each release. A file has the same name whether a person or a script downloaded it, and a repository may host binaries for another project, so compare `top_assets` with the repository's `description` and `homepage`.

Download counts grow with a project's age, so `recent_release_downloads` covers only releases published in the past year. Each sync overwrites the previous counts, so the figure is every download those releases have had since they were published.

`coverage` separates repositories awaiting their first check from those with no releases, no assets, no recorded counts or zero downloads. Counts are stale when the last successful check is more than a month old. Each sync reads up to 1,000 releases, so `over_sync_limit` is true for repositories with more than that, where counts on older releases may date from an earlier sync.

Another way to measure attention is to count the people who open issues or pull requests. Before using that measure, we'd check which projects gain or lose each label and whether we have comparable data for GitHub and smaller forges.
