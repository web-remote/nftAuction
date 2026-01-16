// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/introspection/IERC165.sol";

interface INFTRoyalty is IERC165 {
    function royaltyInfo(
        uint256 tokenId,
        uint256 saleValue
    ) external view returns (address payee, uint256 royaltyValue);
}

contract SimpleNFTMarket is ReentrancyGuard {
    struct NFTListing {
        address owner;
        address nftAddr;
        uint256 tokenId;
        uint256 askPrice;
        bool isAvailable;
    }
    
    struct NFTAuction {
        address owner;
        address nftAddr;
        uint256 tokenId;
        uint256 basePrice;
        uint256 topBid;
        address topBidder;
        uint256 expiryTime;
        bool isRunning;
    }

    mapping(uint256 => NFTListing) public allListings;
    uint256 public listingIdCounter;
    
    mapping(uint256 => NFTAuction) public allAuctions;
    uint256 public auctionIdCounter;
    
    mapping(uint256 => mapping(address => uint256)) public bidRefunds;
    
    uint256 public platformFeeBps = 250;
    address public feeCollector;

    event NFTAddedToListing(
        uint256 indexed listingId,
        address indexed owner,
        address indexed nftAddr,
        uint256 tokenId,
        uint256 askPrice
    );
    
    event NFTRemovedFromListing(uint256 indexed listingId);
    
    event ListingPriceModified(uint256 indexed listingId, uint256 newAskPrice);
    
    event NFTPurchased(
        uint256 indexed listingId,
        address indexed buyer,
        address indexed owner,
        uint256 finalPrice
    );
    
    event AuctionInitiated(
        uint256 indexed auctionId,
        address indexed owner,
        address indexed nftAddr,
        uint256 tokenId,
        uint256 basePrice,
        uint256 expiryTime
    );
    
    event AuctionBidSubmitted(
        uint256 indexed auctionId,
        address indexed bidder,
        uint256 bidAmount
    );
    
    event AuctionConcluded(
        uint256 indexed auctionId,
        address indexed winner,
        uint256 finalBid
    );

    constructor(address _feeCollector) {
        require(_feeCollector != address(0), "Invalid collector address");
        feeCollector = _feeCollector;
    }

    function _validateNFT(address nftAddr, uint256 tokenId) internal view {
        IERC721 nft = IERC721(nftAddr);
        require(nft.ownerOf(tokenId) == msg.sender, "Not NFT owner");
        require(
            nft.getApproved(tokenId) == address(this) || nft.isApprovedForAll(msg.sender, address(this)),
            "Market not authorized"
        );
    }

    function addNFTToMarket(
        address nftAddr,
        uint256 tokenId,
        uint256 askPrice
    ) external returns (uint256) {
        require(askPrice > 0, "Price must be positive");
        require(nftAddr != address(0), "Invalid NFT address");
        
        _validateNFT(nftAddr, tokenId);

        listingIdCounter++;
        allListings[listingIdCounter] = NFTListing({
            owner: msg.sender,
            nftAddr: nftAddr,
            tokenId: tokenId,
            askPrice: askPrice,
            isAvailable: true
        });

        emit NFTAddedToListing(listingIdCounter, msg.sender, nftAddr, tokenId, askPrice);
        return listingIdCounter;
    }

    function removeNFTFromMarket(uint256 listingId) external {
        NFTListing storage listing = allListings[listingId];
        
        require(listing.isAvailable, "Listing not active");
        require(listing.owner == msg.sender, "Not listing owner");
        
        listing.isAvailable = false;
        emit NFTRemovedFromListing(listingId);
    }

    function modifyNFTListingPrice(uint256 listingId, uint256 newAskPrice) external {
        require(newAskPrice > 0, "Price must be positive");
        
        NFTListing storage listing = allListings[listingId];
        require(listing.isAvailable, "Listing not active");
        require(listing.owner == msg.sender, "Not listing owner");
        
        listing.askPrice = newAskPrice;
        emit ListingPriceModified(listingId, newAskPrice);
    }

    function purchaseNFT(uint256 listingId) external payable nonReentrant {
        NFTListing storage listing = allListings[listingId];
        
        require(listing.isAvailable, "Listing not active");
        require(msg.value >= listing.askPrice, "Insufficient funds");
        require(msg.sender != listing.owner, "Cannot buy own NFT");
        
        listing.isAvailable = false;

        uint256 platformFee = (listing.askPrice * platformFeeBps) / 10000;
        (address royaltyPayee, uint256 royaltyAmount) = _fetchRoyaltyInfo(listing.nftAddr, listing.tokenId, listing.askPrice);
        uint256 ownerProceeds = listing.askPrice - platformFee - royaltyAmount;

        IERC721(listing.nftAddr).safeTransferFrom(listing.owner, msg.sender, listing.tokenId);

        if (royaltyAmount > 0 && royaltyPayee != address(0)) {
            (bool royaltySuccess, ) = royaltyPayee.call{value: royaltyAmount}("");
            require(royaltySuccess, "Royalty transfer failed");
        }

        (bool ownerSuccess, ) = listing.owner.call{value: ownerProceeds}("");
        require(ownerSuccess, "Owner proceeds transfer failed");

        (bool feeSuccess, ) = feeCollector.call{value: platformFee}("");
        require(feeSuccess, "Platform fee transfer failed");

        if (msg.value > listing.askPrice) {
            (bool refundSuccess, ) = msg.sender.call{value: msg.value - listing.askPrice}("");
            require(refundSuccess, "Excess funds refund failed");
        }

        emit NFTPurchased(listingId, msg.sender, listing.owner, listing.askPrice);
    }

    function initiateAuction(
        address nftAddr,
        uint256 tokenId,
        uint256 basePrice,
        uint256 durationHours
    ) external returns (uint256) {
        require(basePrice > 0, "Base price must be positive");
        require(durationHours >= 1, "Duration min 1 hour");
        require(nftAddr != address(0), "Invalid NFT address");
        
        _validateNFT(nftAddr, tokenId);

        auctionIdCounter++;
        allAuctions[auctionIdCounter] = NFTAuction({
            owner: msg.sender,
            nftAddr: nftAddr,
            tokenId: tokenId,
            basePrice: basePrice,
            topBid: 0,
            topBidder: address(0),
            expiryTime: block.timestamp + (durationHours * 1 hours),
            isRunning: true
        });

        emit AuctionInitiated(auctionIdCounter, msg.sender, nftAddr, tokenId, basePrice, allAuctions[auctionIdCounter].expiryTime);
        return auctionIdCounter;
    }

    function submitAuctionBid(uint256 auctionId) external payable {
        NFTAuction storage auction = allAuctions[auctionId];
        
        require(auction.isRunning, "Auction not active");
        require(block.timestamp < auction.expiryTime, "Auction expired");
        require(msg.sender != auction.owner, "Owner cannot bid");

        uint256 minBid = (auction.topBid == 0) 
            ? auction.basePrice 
            : (auction.topBid + (auction.topBid * 5 / 100));
        
        require(msg.value >= minBid, "Bid below minimum required");

        if (auction.topBidder != address(0)) {
            bidRefunds[auctionId][auction.topBidder] += auction.topBid;
        }

        auction.topBid = msg.value;
        auction.topBidder = msg.sender;

        emit AuctionBidSubmitted(auctionId, msg.sender, msg.value);
    }

    function withdrawAuctionRefund(uint256 auctionId) external {
        uint256 refundAmount = bidRefunds[auctionId][msg.sender];
        require(refundAmount > 0, "No pending refund");
        
        bidRefunds[auctionId][msg.sender] = 0;
        (bool success, ) = msg.sender.call{value: refundAmount}("");
        require(success, "Refund transfer failed");
    }

    function concludeAuction(uint256 auctionId) external nonReentrant {
        NFTAuction storage auction = allAuctions[auctionId];
        
        require(auction.isRunning, "Auction not active");
        require(block.timestamp >= auction.expiryTime, "Auction not expired");
        
        auction.isRunning = false;

        if (auction.topBidder != address(0)) {
            uint256 platformFee = (auction.topBid * platformFeeBps) / 10000;
            (address royaltyPayee, uint256 royaltyAmount) = _fetchRoyaltyInfo(auction.nftAddr, auction.tokenId, auction.topBid);
            uint256 ownerProceeds = auction.topBid - platformFee - royaltyAmount;

            IERC721(auction.nftAddr).safeTransferFrom(auction.owner, auction.topBidder, auction.tokenId);

            if (royaltyAmount > 0 && royaltyPayee != address(0)) {
                (bool royaltySuccess, ) = royaltyPayee.call{value: royaltyAmount}("");
                require(royaltySuccess, "Royalty transfer failed");
            }

            (bool ownerSuccess, ) = auction.owner.call{value: ownerProceeds}("");
            require(ownerSuccess, "Owner proceeds transfer failed");

            (bool feeSuccess, ) = feeCollector.call{value: platformFee}("");
            require(feeSuccess, "Platform fee transfer failed");
        }

        emit AuctionConcluded(auctionId, auction.topBidder, auction.topBid);
    }

    function _fetchRoyaltyInfo(
        address nftAddr,
        uint256 tokenId,
        uint256 saleValue
    ) internal view returns (address payee, uint256 royaltyValue) {
        if (IERC165(nftAddr).supportsInterface(type(INFTRoyalty).interfaceId)) {
            (payee, royaltyValue) = INFTRoyalty(nftAddr).royaltyInfo(tokenId, saleValue);
        } else {
            payee = address(0);
            royaltyValue = 0;
        }
    }

    function getNFTListing(uint256 listingId) external view returns (
        address owner,
        address nftAddr,
        uint256 tokenId,
        uint256 askPrice,
        bool isAvailable
    ) {
        NFTListing memory listing = allListings[listingId];
        return (listing.owner, listing.nftAddr, listing.tokenId, listing.askPrice, listing.isAvailable);
    }

    function getNFTAuction(uint256 auctionId) external view returns (
        address owner,
        address nftAddr,
        uint256 tokenId,
        uint256 basePrice,
        uint256 topBid,
        address topBidder,
        uint256 expiryTime,
        bool isRunning
    ) {
        NFTAuction memory auction = allAuctions[auctionId];
        return (
            auction.owner,
            auction.nftAddr,
            auction.tokenId,
            auction.basePrice,
            auction.topBid,
            auction.topBidder,
            auction.expiryTime,
            auction.isRunning
        );
    }

    function setPlatformFeeBps(uint256 newFeeBps) external {
        require(msg.sender == feeCollector, "Unauthorized: only collector");
        require(newFeeBps <= 1000, "Fee max 10%");
        platformFeeBps = newFeeBps;
    }

    function updateFeeCollector(address newCollector) external {
        require(msg.sender == feeCollector, "Unauthorized: only collector");
        require(newCollector != address(0), "Invalid collector address");
        feeCollector = newCollector;
    }
}