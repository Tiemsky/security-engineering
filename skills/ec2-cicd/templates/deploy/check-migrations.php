<?php

declare(strict_types=1);

/*
 * check-migrations.php <fichier-de-migration>...
 *
 * Refuse les migrations qui détruisent ou renomment de la structure dans up() : l'ancienne version de l'application
 * tourne encore pendant la bascule blue/green (et sert le rollback), elle casserait sur une colonne disparue.
 * Méthode "expand and contract" : ajouter d'abord, déployer, supprimer dans une release ultérieure.
 *
 * Seul up() est examiné (down() supprime légitimement ce que up() a créé). Une exception relue en revue s'écrit dans le
 * fichier, avec une raison :
 *
 *     // ec2-cicd: destructive-ok colonne inutilisée depuis la release du 2026-11-02
 *
 * Sortie : une ligne par constat (fichier:ligne), code 1 s'il y en a au moins un. Aucune dépendance, PHP 8.0 ou plus.
 */

const DESTRUCTIVE_METHODS = [
    'dropcolumn'              => 'supprime une colonne',
    'dropcolumns'             => 'supprime des colonnes',
    'drop'                    => 'supprime une table',
    'dropifexists'            => 'supprime une table',
    'droptimestamps'          => 'supprime des colonnes',
    'dropsoftdeletes'         => 'supprime une colonne',
    'dropremembertoken'       => 'supprime une colonne',
    'dropmorphs'              => 'supprime des colonnes',
    'dropconstrainedforeignid' => 'supprime une colonne',
    'renamecolumn'            => 'renomme une colonne',
    'rename'                  => 'renomme une table',
    'change'                  => 'modifie le type d\'une colonne',
];

const DESTRUCTIVE_SQL = '/\bDROP\s+(TABLE|COLUMN|SCHEMA)\b|\bRENAME\s+(TO|COLUMN)\b|\bTRUNCATE\b|\bALTER\s+COLUMN\b[^;]*\b(TYPE|DROP)\b/i';
const ANNOTATION = '/ec2-cicd:\s*destructive-ok\s+\S+/';

/** @return list<string> constats pour un fichier */
function check_file(string $path): array
{
    $code = @file_get_contents($path);
    if ($code === false) {
        return ["$path: fichier illisible"];
    }
    $tokens = PhpToken::tokenize($code);
    $n = count($tokens);

    foreach ($tokens as $t) {
        if (($t->id === T_COMMENT || $t->id === T_DOC_COMMENT) && preg_match(ANNOTATION, $t->text) === 1) {
            return []; // exception documentée dans le fichier
        }
    }

    $findings = [];
    for ($i = 0; $i < $n; $i++) {
        if ($tokens[$i]->id !== T_FUNCTION) {
            continue;
        }
        $j = next_significant($tokens, $i + 1);
        if ($j === null || strtolower($tokens[$j]->text) !== 'up') {
            continue;
        }
        // corps de up() : de l'accolade ouvrante à l'accolade fermante correspondante
        $depth = 0;
        $started = false;
        for ($k = $j; $k < $n; $k++) {
            $text = $tokens[$k]->text;
            if ($text === '{' || $tokens[$k]->id === T_CURLY_OPEN || $tokens[$k]->id === T_DOLLAR_OPEN_CURLY_BRACES) {
                $depth++;
                $started = true;
                continue;
            }
            if ($text === '}') {
                $depth--;
                if ($started && $depth === 0) {
                    break;
                }
                continue;
            }
            if (!$started) {
                continue;
            }
            $id = $tokens[$k]->id;
            if ($id === T_STRING) {
                $name = strtolower($text);
                $prev = previous_significant($tokens, $k - 1);
                $next = next_significant($tokens, $k + 1);
                $isCall = $next !== null && $tokens[$next]->text === '(';
                $isMember = $prev !== null && in_array($tokens[$prev]->text, ['->', '::', '?->'], true);
                if ($isCall && $isMember && isset(DESTRUCTIVE_METHODS[$name])) {
                    $findings[] = sprintf('%s:%d  %s() dans up() : %s', $path, $tokens[$k]->line, $text, DESTRUCTIVE_METHODS[$name]);
                }
            } elseif ($id === T_CONSTANT_ENCAPSED_STRING || $id === T_ENCAPSED_AND_WHITESPACE) {
                if (preg_match(DESTRUCTIVE_SQL, $text) === 1) {
                    $findings[] = sprintf('%s:%d  SQL destructif dans up()', $path, $tokens[$k]->line);
                }
            }
        }
    }

    return $findings;
}

function next_significant(array $tokens, int $from): ?int
{
    for ($i = $from, $n = count($tokens); $i < $n; $i++) {
        if (!$tokens[$i]->isIgnorable()) {
            return $i;
        }
    }
    return null;
}

function previous_significant(array $tokens, int $from): ?int
{
    for ($i = $from; $i >= 0; $i--) {
        if (!$tokens[$i]->isIgnorable()) {
            return $i;
        }
    }
    return null;
}

if (PHP_SAPI === 'cli' && realpath($_SERVER['SCRIPT_FILENAME'] ?? '') === __FILE__) {
    $files = array_slice($argv, 1);
    if ($files === []) {
        fwrite(STDERR, "usage : php check-migrations.php <fichier>...\n");
        exit(2);
    }
    $all = [];
    foreach ($files as $file) {
        array_push($all, ...check_file($file));
    }
    if ($all === []) {
        echo count($files) . " migration(s) examinée(s) : aucune structure détruite ou renommée dans up().\n";
        exit(0);
    }
    foreach ($all as $line) {
        echo $line . "\n";
    }
    echo "\nMéthode expand and contract : déployer d'abord la nouvelle structure (l'ancienne version tourne encore pendant la bascule\n"
       . "et sert le rollback), supprimer ou renommer dans une release ultérieure. Exception relue en revue : ajouter dans le fichier\n"
       . "un commentaire « // ec2-cicd: destructive-ok <raison> ».\n";
    exit(1);
}
