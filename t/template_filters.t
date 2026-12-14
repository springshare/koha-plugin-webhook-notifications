#!/usr/bin/perl

# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# Koha is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.

use Modern::Perl;

use Test::More;
use Data::Dumper;
use File::Find;
use File::Slurp qw( read_file );

use t::lib::QA::TemplateFilters;

my @templates;
find(sub { push @templates, $File::Find::name if /\.tt$/ }, 'Koha');

ok(@templates, 'found plugin templates');

for my $template (@templates) {
    my @errors = t::lib::QA::TemplateFilters::missing_filters(scalar read_file($template));
    is(scalar @errors, 0, "$template filters every variable") or diag Dumper \@errors;
}

done_testing;
