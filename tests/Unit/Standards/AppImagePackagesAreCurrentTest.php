<?php

declare(strict_types=1);

namespace Tests\Unit\Standards;

use PHPUnit\Framework\TestCase;
use PHPUnit\Framework\Attributes\Test;
use PHPUnit\Framework\Attributes\DataProvider;

/** Runs inside the image the gate builds, so it reads that image's own apk database. */
final class AppImagePackagesAreCurrentTest extends TestCase
{
    private const APK_DATABASE = '/lib/apk/db/installed';

    /**
     * Card 1263: CVE-2026-11979, 86138-86140, 86142-86144 (libxml2), 111497 (brotli), 92392 (curl).
     * Card 2055: busybox and zlib, as Alpine 3.24 numbers its fixed releases.
     */
    private const FLOORS = [
        'libxml2'     => '2.13.9-r5',
        'brotli-libs' => '1.2.1-r0',
        'curl'        => '8.23.0-r0',
        'libcurl'     => '8.23.0-r0',
        'busybox'     => '1.37.0-r35',
        'zlib'        => '1.4-r0',
    ];

    /** Card 2208: the web image does not carry it, and a floor in that image's apk line would install it. */
    private const APP_ONLY_FLOORS = ['sqlite-libs' => '3.54.1-r2'];

    private const WEB_FLOORS_SCRIPT = __DIR__.'/../../../scripts/stock-image-floors.sh';

    private const WEB_DOCKERFILE = __DIR__.'/../../../docker/web/Dockerfile';

    #[Test]
    public function the_app_image_runs_the_alpine_release_the_floors_were_read_for(): void
    {
        $this->assertMatchesRegularExpression(
            '/^3\.24\.\d+$/',
            trim((string) file_get_contents('/etc/alpine-release')),
            'The app image is not on Alpine 3.24. On 3.25 busybox has a higher number without the fix, so its '
            .'floor passes while the hole is open: a move to 3.25 must set its own busybox floor (card 2055).'
        );
    }

    #[Test]
    public function the_web_dockerfile_raises_each_package_to_its_floor(): void
    {
        preg_match('/^RUN apk add --no-cache --upgrade (.*)$/m', (string) file_get_contents(self::WEB_DOCKERFILE), $layer);
        preg_match_all("/'([a-z0-9-]+)>=([^']+)'/", $layer[1] ?? '', $raised);

        $this->assertSame(
            self::FLOORS,
            array_combine($raised[1], $raised[2]),
            'docker/web/Dockerfile does not raise every floored package to its floor, so the web image ships '
            .'whatever its nginx tag carries.'
        );
    }

    #[Test]
    public function the_web_image_check_holds_the_same_floors(): void
    {
        $script = (string) file_get_contents(self::WEB_FLOORS_SCRIPT);

        if (preg_match('/^FLOORS=\((.*)\)$/m', $script, $line) !== 1) {
            $this->fail('scripts/stock-image-floors.sh carries no FLOORS=(…) line.');
        }

        $floors = [];
        foreach (preg_split('/\s+/', trim($line[1])) ?: [] as $pair) {
            [$package, $floor] = explode('=', $pair, 2) + [1 => ''];
            $floors[$package] = $floor;
        }

        $this->assertSame(
            self::FLOORS,
            $floors,
            'scripts/stock-image-floors.sh holds the web image to other floors than this test holds the app image to; '
            .'a fix raised in one and not the other leaves that image on the vulnerable release.'
        );
    }

    /** @return iterable<string, array{string, string}> */
    public static function floors(): iterable
    {
        foreach ([...self::FLOORS, ...self::APP_ONLY_FLOORS] as $package => $floor) {
            yield $package => [$package, $floor];
        }
    }

    #[Test]
    #[DataProvider('floors')]
    public function the_app_image_carries_each_package_at_or_above_its_security_floor(string $package, string $floor): void
    {
        $installed = $this->installedVersion($package);

        $this->assertContains(
            $this->apkCompare($installed, $floor),
            ['=', '>'],
            "The app image ships {$package} {$installed}, below its floor {$floor}, so the CVEs fixed there are "
            ."live. docker/app/Dockerfile holds it with `apk add '{$package}>={$floor}'`."
        );
    }

    private function installedVersion(string $package): string
    {
        $this->assertFileIsReadable(
            self::APK_DATABASE,
            'No apk database: this suite is running outside the app image, which T2 forbids.'
        );

        $database = (string) file_get_contents(self::APK_DATABASE);

        if (preg_match('/^P:'.preg_quote($package, '/').'\nV:(\S+)$/m', $database, $found) !== 1) {
            $this->fail("{$package} is not installed in the app image.");
        }

        return $found[1];
    }

    private function apkCompare(string $left, string $right): string
    {
        $process = proc_open(['apk', 'version', '-t', $left, $right], [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);

        $this->assertIsResource($process, 'apk could not be started.');

        $answer = trim((string) stream_get_contents($pipes[1]));
        $errors = trim((string) stream_get_contents($pipes[2]));
        $exit = proc_close($process);

        $this->assertSame(0, $exit, "apk version -t {$left} {$right} failed: {$errors}");

        return $answer;
    }
}
