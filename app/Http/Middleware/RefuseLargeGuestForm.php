<?php

declare(strict_types=1);

namespace App\Http\Middleware;

use Closure;
use Illuminate\Http\Request;
use Symfony\Component\HttpFoundation\Response;
use Illuminate\Http\Exceptions\PostTooLargeException;

final class RefuseLargeGuestForm
{
    private const MAX_BYTES = 16384;

    /** @param Closure(Request): Response $next */
    public function handle(Request $request, Closure $next): Response
    {
        $length = $request->server('CONTENT_LENGTH');

        if (is_numeric($length) && (int) $length > self::MAX_BYTES) {
            throw new PostTooLargeException('The form is too large.');
        }

        return $next($request);
    }
}
