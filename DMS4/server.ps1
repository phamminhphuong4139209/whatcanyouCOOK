param(
  [int]$Port = 8080,
  [string]$ApiKey = $env:GEMINI_API_KEY
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Prefix = "http://localhost:$Port/"

function Write-JsonResponse {
  param(
    [Parameter(Mandatory = $true)]$Context,
    [Parameter(Mandatory = $true)][int]$StatusCode,
    [Parameter(Mandatory = $true)]$Payload
  )

  $json = $Payload | ConvertTo-Json -Depth 10
  $buffer = [System.Text.Encoding]::UTF8.GetBytes($json)
  $Context.Response.StatusCode = $StatusCode
  $Context.Response.ContentType = "application/json; charset=utf-8"
  $Context.Response.ContentLength64 = $buffer.Length
  $Context.Response.OutputStream.Write($buffer, 0, $buffer.Length)
  $Context.Response.OutputStream.Close()
}

function Write-FileResponse {
  param(
    [Parameter(Mandatory = $true)]$Context,
    [Parameter(Mandatory = $true)][string]$FilePath
  )

  $extension = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
  $contentType = switch ($extension) {
    ".html" { "text/html; charset=utf-8" }
    ".png"  { "image/png" }
    ".jpg"  { "image/jpeg" }
    ".jpeg" { "image/jpeg" }
    ".css"  { "text/css; charset=utf-8" }
    ".js"   { "application/javascript; charset=utf-8" }
    default { "application/octet-stream" }
  }

  $bytes = [System.IO.File]::ReadAllBytes($FilePath)
  $Context.Response.StatusCode = 200
  $Context.Response.ContentType = $contentType
  $Context.Response.ContentLength64 = $bytes.Length
  $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
  $Context.Response.OutputStream.Close()
}

function Read-RequestBody {
  param([Parameter(Mandatory = $true)]$Request)

  $reader = New-Object System.IO.StreamReader($Request.InputStream, $Request.ContentEncoding)
  try {
    return $reader.ReadToEnd()
  } finally {
    $reader.Close()
  }
}

function Get-ErrorText {
  param([Parameter(Mandatory = $true)]$ErrorRecord)

  $response = $ErrorRecord.Exception.Response
  if ($null -eq $response) {
    return [string]$ErrorRecord.Exception.Message
  }

  try {
    $stream = $response.GetResponseStream()
    if ($null -eq $stream) {
      return [string]$ErrorRecord.Exception.Message
    }

    $reader = New-Object System.IO.StreamReader($stream)
    try {
      $text = $reader.ReadToEnd()
      if ([string]::IsNullOrWhiteSpace($text)) {
        return [string]$ErrorRecord.Exception.Message
      }
      return $text
    } finally {
      $reader.Close()
    }
  } catch {
    return [string]$ErrorRecord.Exception.Message
  }
}

function ConvertFrom-JsonSafe {
  param([Parameter(Mandatory = $true)][string]$Text)

  try {
    return $Text | ConvertFrom-Json
  } catch {
    $match = [regex]::Match($Text, '\{[\s\S]*\}')
    if (-not $match.Success) {
      throw
    }

    return $match.Value | ConvertFrom-Json
  }
}

function Get-GeminiDish {
  param(
    [Parameter(Mandatory = $true)][string[]]$Ingredients,
    [Parameter(Mandatory = $true)][string]$ApiKey
  )

  $prompt = @(
    "Return valid JSON only."
    '{ "name": "...", "description": "..." }'
    "The name must be a short common dish name such as onigiri, omurice, omelet, fried rice, soup, or stew."
    "The description must be around 50 words, explain the dish briefly, and suggest extra ingredients or seasoning such as salt, sugar, pepper, soy sauce, or butter."
    "Ingredients: $($Ingredients -join ', ')"
  ) -join "`n"

  $uri = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:generateContent?key=$ApiKey"
  $payload = @{
    contents = @(
      @{
        parts = @(
          @{
            text = $prompt
          }
        )
      }
    )
    generationConfig = @{
      temperature = 0.6
      topP = 0.9
      responseMimeType = "application/json"
    }
  } | ConvertTo-Json -Depth 10

  try {
    $response = Invoke-RestMethod -Uri $uri -Method Post -ContentType "application/json" -Body $payload
  } catch {
    $message = Get-ErrorText -ErrorRecord $_
    throw "Gemini request failed: $message"
  }

  $parts = @($response.candidates[0].content.parts)
  $text = ($parts | ForEach-Object { $_.text }) -join ""

  if ([string]::IsNullOrWhiteSpace($text)) {
    throw "Gemini returned an empty response."
  }

  $data = ConvertFrom-JsonSafe -Text $text
  $name = [string]$data.name
  $description = [string]$data.description

  if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($description)) {
    throw "Gemini returned incomplete dish data."
  }

  return @{
    name = $name.Trim().Substring(0, [Math]::Min($name.Trim().Length, 28))
    description = $description.Trim()
  }
}

function Resolve-StaticFile {
  param([Parameter(Mandatory = $true)][string]$Path)

  $decoded = [System.Uri]::UnescapeDataString($Path)

  switch ($decoded) {
    "/" { return (Join-Path $Root "index.html") }
    "/index.html" { return (Join-Path $Root "index.html") }
    "/main.html" { return (Join-Path $Root "main.html") }
    default {
      if ($decoded.StartsWith("/images/")) {
        $fileName = $decoded.Substring("/images/".Length)
        if ($fileName.Contains("..")) {
          return $null
        }
        return (Join-Path (Join-Path $Root "images") $fileName)
      }
      return $null
    }
  }
}

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add($Prefix)
$listener.Start()

Write-Host ""
Write-Host "Local server running at $Prefix" -ForegroundColor Green
Write-Host "Open $Prefix in your browser." -ForegroundColor Green
if ([string]::IsNullOrWhiteSpace($ApiKey)) {
  Write-Host "No Gemini API key provided. Start with: powershell -ExecutionPolicy Bypass -File .\server.ps1 -ApiKey `"YOUR_KEY`"" -ForegroundColor Yellow
}
Write-Host "Press Ctrl+C to stop." -ForegroundColor DarkGray
Write-Host ""

try {
  while ($listener.IsListening) {
    try {
      $context = $listener.GetContext()
    } catch [System.Net.HttpListenerException] {
      break
    }

    try {
      $request = $context.Request
      $path = $request.Url.AbsolutePath

      if ($request.HttpMethod -eq "POST" -and $path -eq "/api/cook") {
        if ([string]::IsNullOrWhiteSpace($ApiKey)) {
          Write-JsonResponse -Context $context -StatusCode 500 -Payload @{
            error = "Server is missing a Gemini API key. Start server.ps1 with -ApiKey or set GEMINI_API_KEY."
          }
          continue
        }

        $bodyText = Read-RequestBody -Request $request
        if ([string]::IsNullOrWhiteSpace($bodyText)) {
          Write-JsonResponse -Context $context -StatusCode 400 -Payload @{ error = "Request body is empty." }
          continue
        }

        try {
          $body = $bodyText | ConvertFrom-Json
        } catch {
          Write-JsonResponse -Context $context -StatusCode 400 -Payload @{ error = "Request body must be valid JSON." }
          continue
        }

        $ingredients = @($body.ingredients | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
        if ($ingredients.Count -eq 0) {
          Write-JsonResponse -Context $context -StatusCode 400 -Payload @{ error = "At least one ingredient is required." }
          continue
        }

        try {
          $dish = Get-GeminiDish -Ingredients $ingredients -ApiKey $ApiKey
          Write-JsonResponse -Context $context -StatusCode 200 -Payload $dish
        } catch {
          Write-JsonResponse -Context $context -StatusCode 502 -Payload @{ error = $_.Exception.Message }
        }

        continue
      }

      $filePath = Resolve-StaticFile -Path $path
      if ($null -ne $filePath -and (Test-Path -LiteralPath $filePath -PathType Leaf)) {
        Write-FileResponse -Context $context -FilePath $filePath
        continue
      }

      Write-JsonResponse -Context $context -StatusCode 404 -Payload @{ error = "Not found." }
    } catch {
      if ($context -and $context.Response -and $context.Response.OutputStream.CanWrite) {
        Write-JsonResponse -Context $context -StatusCode 500 -Payload @{ error = $_.Exception.Message }
      }
    }
  }
} finally {
  $listener.Stop()
  $listener.Close()
}
