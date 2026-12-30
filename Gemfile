source "https://rubygems.org"

gem "jekyll", "~> 4.4"

group :jekyll_plugins do
  gem "jekyll-feed", "~> 0.18"
end

install_if -> { RUBY_PLATFORM =~ %r!mingw|mswin|java! } do
  gem "tzinfo", "~> 2.0"
  gem "tzinfo-data"
end

gem "wdm", "~> 0.2.0", :install_if => Gem.win_platform?

gem "bigdecimal"
gem "mini_magick", "~> 5.4"
gem "nokogiri", "~> 1.20"

# eventmachine 1.2.7 fails to compile on Ruby 4.1 (Data_Wrap_Struct removed); remove once a new release is published
gem "eventmachine", github: "eventmachine/eventmachine"
